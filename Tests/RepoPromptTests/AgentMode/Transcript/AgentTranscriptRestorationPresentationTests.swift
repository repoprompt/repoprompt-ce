import Combine
import Foundation
import MCP
import os
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Table-driven precedence for the pure Agent transcript pane classifier (§4.4).
final class AgentTranscriptPanePresentationTests: XCTestCase {
    private final class SessionObject {}

    private let workspaceID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let tabID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
    private let savedSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!
    private let bindingGeneration = UUID(uuidString: "00000000-0000-0000-0000-0000000000D1")!
    private let attemptID = UUID(uuidString: "00000000-0000-0000-0000-0000000000E1")!
    private let otherTabID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
    private let incomingWorkspaceID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
    private let session = SessionObject()

    private var owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner {
        .init(workspaceID: workspaceID, activationEpoch: 1)
    }

    private var savedScope: AgentSessionPresentationScope {
        boundScope(generation: bindingGeneration, transition: 1)
    }

    /// Same tab and saved-session UUID, new binding incarnation: a same-ID rebind.
    private var reboundSavedScope: AgentSessionPresentationScope {
        boundScope(generation: UUID(uuidString: "00000000-0000-0000-0000-0000000000D2")!, transition: 2)
    }

    private func boundScope(generation: UUID, transition: UInt64) -> AgentSessionPresentationScope {
        AgentSessionPresentationScope(
            owner: owner,
            tabID: tabID,
            sessionIdentity: ObjectIdentifier(session),
            binding: AgentPersistentSessionBindingIdentity(
                tabID: tabID,
                sessionID: savedSessionID,
                generation: generation
            ),
            bindingTransitionGeneration: transition
        )
    }

    private func attempt(_ scope: AgentSessionPresentationScope) -> AgentPersistedLoadAttempt {
        AgentPersistedLoadAttempt(scope: scope, attemptID: attemptID, sourceItemsRevision: 7)
    }

    private func savedLoadingRecord(_ scope: AgentSessionPresentationScope) -> AgentSessionPresentationRecord {
        AgentSessionPresentationRecord(scope: scope, phase: .loading(attempt(scope)))
    }

    private func savedSettledRecord(
        _ scope: AgentSessionPresentationScope,
        _ exit: AgentPersistedLoadExit
    ) -> AgentSessionPresentationRecord {
        AgentSessionPresentationRecord(scope: scope, phase: .settled(attempt(scope), exit))
    }

    private func resolve(
        target: AgentTranscriptPaneTarget,
        content: AgentTranscriptPaneContentFacts? = nil,
        liveRunScope: AgentSessionPresentationScope? = nil,
        localConversation: AgentTranscriptPanePresentation.LocalConversation? = nil,
        isDiscoveryPending: Bool = false,
        record: AgentSessionPresentationRecord? = nil
    ) -> AgentTranscriptPanePresentation {
        AgentTranscriptPanePresentation.resolve(
            .init(
                target: target,
                content: content,
                localConversation: localConversation,
                liveRunScope: liveRunScope,
                isDiscoveryPending: isDiscoveryPending,
                record: record
            )
        )
    }

    private func target(scope: AgentSessionPresentationScope?) -> AgentTranscriptPaneTarget {
        AgentTranscriptPaneTarget(
            owner: .owner(owner),
            tabID: tabID,
            sessionActivationGeneration: 1,
            scope: scope
        )
    }

    func testSavedPayloadLoadingWithNoContentRestoresInsteadOfWelcome() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            record: savedLoadingRecord(scope)
        )

        XCTAssertEqual(presentation, .restoring)
    }

    /// §4.4 row 1: rows from the previous incarnation of a same-ID rebind are stale.
    func testContentFromPreviousBindingIncarnationIsNotPresentedForReboundTarget() {
        let current = reboundSavedScope
        let presentation = resolve(
            target: target(scope: current),
            content: AgentTranscriptPaneContentFacts(scope: savedScope, hasUsableContent: true),
            record: savedLoadingRecord(current)
        )

        XCTAssertEqual(presentation, .restoring)
    }

    /// §4.4 row 3: a current run or pending interaction with no rows is not restoring/welcome.
    func testCurrentRunWithoutRowsPresentsRunningDuringSavedLoad() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            liveRunScope: scope,
            record: savedLoadingRecord(scope)
        )

        XCTAssertEqual(presentation, .runningOrWaiting)
    }

    /// §4.4 row 4: an unmaterialized tab whose binding discovery is unresolved is not fresh.
    func testPendingDiscoveryForUnmaterializedTabHasNoRestorationStatus() {
        XCTAssertEqual(resolve(target: target(scope: nil), isDiscoveryPending: true), .resolving)
    }

    /// §4.4 row 8: a saved payload that settled missing, with no content, is explicit and retryable.
    func testSavedMissingPayloadWithoutContentIsUnavailableWithRetry() {
        let scope = savedScope
        let paneTarget = target(scope: scope)
        let presentation = resolve(
            target: paneTarget,
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            record: savedSettledRecord(scope, .missingPayload)
        )

        let expectedRetry = AgentTranscriptRetryTarget(target: paneTarget, attemptID: attemptID, sourceItemsRevision: 7)
        XCTAssertEqual(presentation, .unavailable(.missing, retry: expectedRetry))
    }

    /// §4.4 row 8: a failed read is distinguished from a missing payload.
    func testSavedLoadFailureWithoutContentIsUnavailableWithDistinctReason() {
        let scope = savedScope
        let paneTarget = target(scope: scope)
        let presentation = resolve(
            target: paneTarget,
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            record: savedSettledRecord(scope, .loadFailed)
        )

        let expectedRetry = AgentTranscriptRetryTarget(target: paneTarget, attemptID: attemptID, sourceItemsRevision: 7)
        XCTAssertEqual(presentation, .unavailable(.loadFailed, retry: expectedRetry))
    }

    /// §4.3/§4.4 row 8: cancelling the current saved attempt with no successor is interrupted, not fresh.
    func testCancelledCurrentSavedAttemptWithoutSuccessorIsInterruptedWithRetry() {
        let scope = savedScope
        let paneTarget = target(scope: scope)
        let presentation = resolve(
            target: paneTarget,
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            record: savedSettledRecord(scope, .cancelled)
        )

        let expectedRetry = AgentTranscriptRetryTarget(target: paneTarget, attemptID: attemptID, sourceItemsRevision: 7)
        XCTAssertEqual(presentation, .unavailable(.interrupted, retry: expectedRetry))
    }

    /// §4.4 row 9: suppressed persistence is explicit and offers no Retry.
    func testSavedTargetWithSuppressedPersistenceIsUnavailableWithoutRetry() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            record: savedSettledRecord(scope, .persistenceSuppressed)
        )

        XCTAssertEqual(presentation, .unavailable(.persistenceSuppressed, retry: nil))
    }

    /// §4.4 row 1: load evidence from the previous incarnation is rejected, never shown as a failure.
    func testPreviousIncarnationLoadOutcomeIsRejectedForReboundTarget() {
        let current = reboundSavedScope
        let presentation = resolve(
            target: target(scope: current),
            content: AgentTranscriptPaneContentFacts(scope: current, hasUsableContent: false),
            record: savedSettledRecord(savedScope, .missingPayload)
        )

        XCTAssertEqual(presentation, .resolving)
    }

    /// §4.2: empty rows on a bound target with no lifecycle record never authorize welcome.
    func testBoundTargetWithoutPresentationRecordIsNotInferredFresh() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false)
        )

        XCTAssertEqual(presentation, .resolving)
    }

    /// §4.4 row 6: an applied payload is not welcome until this scope's projection has committed.
    func testAppliedPayloadAwaitingCurrentProjectionKeepsRestoring() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: reboundSavedScope, hasUsableContent: false),
            record: savedSettledRecord(scope, .payloadApplied)
        )

        XCTAssertEqual(presentation, .restoring)
    }

    /// §4.3/§4.4 row 10: a source-superseded load reclassifies only from this scope's local projection.
    func testSourceSupersededLoadAwaitingCurrentLocalProjectionKeepsRestoring() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: reboundSavedScope, hasUsableContent: false),
            record: savedSettledRecord(scope, .sourceRevisionSuperseded)
        )

        XCTAssertEqual(presentation, .restoring)
    }

    /// §4.5: a switch target whose owner is not installed yet restores instead of showing welcome.
    func testAwaitingOwnerDuringSwitchHasNoRestorationStatus() {
        let awaiting = AgentTranscriptPaneTarget(
            owner: .awaitingOwner(workspaceID: workspaceID),
            tabID: tabID,
            sessionActivationGeneration: 1,
            scope: nil
        )

        XCTAssertEqual(resolve(target: awaiting), .resolving)
    }

    /// §4.4 row 1: a target carrying an outgoing owner's scope is inconsistent; its rows are not shown.
    func testTargetScopeFromDifferentOwnerIsRejected() {
        let outgoing = savedScope
        let incomingOwner = AgentWorkspaceSessionIndexStore.SessionIndexOwner(workspaceID: workspaceID, activationEpoch: 2)
        let inconsistent = AgentTranscriptPaneTarget(
            owner: .owner(incomingOwner),
            tabID: tabID,
            sessionActivationGeneration: 1,
            scope: outgoing
        )
        let presentation = resolve(
            target: inconsistent,
            content: AgentTranscriptPaneContentFacts(scope: outgoing, hasUsableContent: true),
            record: savedLoadingRecord(outgoing)
        )

        XCTAssertEqual(presentation, .resolving)
    }

    /// §4.4 row 1: a target whose scope belongs to another tab (outgoing selection) is rejected.
    func testTargetScopeFromDifferentTabIsRejected() {
        let outgoingTabScope = savedScope
        let selectedTabID = otherTabID
        let inconsistent = AgentTranscriptPaneTarget(
            owner: .owner(owner),
            tabID: selectedTabID,
            sessionActivationGeneration: 2,
            scope: outgoingTabScope
        )
        let presentation = resolve(
            target: inconsistent,
            content: AgentTranscriptPaneContentFacts(scope: outgoingTabScope, hasUsableContent: true),
            record: savedLoadingRecord(outgoingTabScope)
        )

        XCTAssertEqual(presentation, .resolving)
    }

    /// §4.4 row 1: loading evidence from a replaced attempt is discarded, not treated as current work.
    /// §4.4 row 2: archived-only history is usable content and is not hidden behind a failure.
    func testArchivedOnlyHistoryDuringFailureIsPresentedAsTranscript() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false, hasArchivedHistory: true),
            record: savedSettledRecord(scope, .loadFailed)
        )

        XCTAssertEqual(presentation, .transcript)
    }

    /// §4.4 row 6: a scheduled-but-not-started saved load restores; no content alone is not welcome.
    func testScheduledSavedLoadNotYetStartedRestores() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            record: AgentSessionPresentationRecord(scope: scope, phase: .notStarted)
        )

        XCTAssertEqual(presentation, .restoring)
    }

    /// §4.3 alreadyLoaded: local settlement is not welcome until this scope's projection is current.
    /// §4.4 row 1/§4.5: while awaiting workspace B's owner, workspace A's outgoing rows are not shown.
    func testAwaitingOwnerRejectsOutgoingWorkspaceScope() {
        let outgoing = savedScope
        let awaiting = AgentTranscriptPaneTarget(
            owner: .awaitingOwner(workspaceID: incomingWorkspaceID),
            tabID: tabID,
            sessionActivationGeneration: 2,
            scope: outgoing
        )
        let presentation = resolve(
            target: awaiting,
            content: AgentTranscriptPaneContentFacts(scope: outgoing, hasUsableContent: true),
            record: savedLoadingRecord(outgoing)
        )

        XCTAssertEqual(presentation, .resolving)
    }

    /// §4.5: same-workspace owner replacement; the old owner's scope is not authorized before installation.
    func testAwaitingOwnerRejectsPreviousOwnerScopeOfSameWorkspace() {
        let previousOwnerScope = savedScope
        let awaiting = AgentTranscriptPaneTarget(
            owner: .awaitingOwner(workspaceID: workspaceID),
            tabID: tabID,
            sessionActivationGeneration: 2,
            scope: previousOwnerScope
        )
        let presentation = resolve(
            target: awaiting,
            content: AgentTranscriptPaneContentFacts(scope: previousOwnerScope, hasUsableContent: true),
            record: savedLoadingRecord(previousOwnerScope)
        )

        XCTAssertEqual(presentation, .resolving)
    }

    /// §4.4 row 1: load evidence must be the full qualified attempt for this scope, not just its UUID.
    func testAttemptQualifiedForAnotherIncarnationIsNotLoadEvidence() {
        let scope = savedScope
        let foreignAttempt = AgentPersistedLoadAttempt(
            scope: reboundSavedScope,
            attemptID: attemptID,
            sourceItemsRevision: 7
        )
        let emptyContent = AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false)

        let loading = resolve(
            target: target(scope: scope),
            content: emptyContent,
            record: AgentSessionPresentationRecord(scope: scope, phase: .loading(foreignAttempt))
        )
        let settled = resolve(
            target: target(scope: scope),
            content: emptyContent,
            record: AgentSessionPresentationRecord(
                scope: scope,
                phase: .settled(foreignAttempt, .loadFailed)
            )
        )
        let withCurrentContent = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: true),
            record: AgentSessionPresentationRecord(
                scope: scope,
                phase: .settled(foreignAttempt, .loadFailed)
            )
        )

        XCTAssertEqual(loading, .resolving, "loading")
        XCTAssertEqual(settled, .resolving, "settled")
        XCTAssertEqual(withCurrentContent, .transcript, "current content wins over stale load evidence")
    }

    /// §4.1/§4.5: a settled no-workspace target cannot carry an outgoing materialized scope.
    func testNoWorkspaceTargetRejectsOutgoingScope() {
        let outgoing = savedScope
        let noWorkspace = AgentTranscriptPaneTarget(
            owner: .noWorkspace,
            tabID: tabID,
            sessionActivationGeneration: 3,
            scope: outgoing
        )
        let presentation = resolve(
            target: noWorkspace,
            content: AgentTranscriptPaneContentFacts(scope: outgoing, hasUsableContent: true),
            record: savedLoadingRecord(outgoing)
        )

        XCTAssertEqual(presentation, .resolving)
    }

    /// §4.5 mandated unavailable copy, independent of any error description.
    func testUnavailableReasonsUseSpecifiedCopy() {
        XCTAssertEqual(AgentTranscriptPanePresentation.UnavailableReason.missing.message, "This saved conversation could not be found.")
        XCTAssertEqual(AgentTranscriptPanePresentation.UnavailableReason.loadFailed.message, "This saved conversation could not be loaded.")
        XCTAssertEqual(AgentTranscriptPanePresentation.UnavailableReason.interrupted.message, "Conversation restoration was interrupted.")
        XCTAssertEqual(
            AgentTranscriptPanePresentation.UnavailableReason.persistenceSuppressed.message,
            "Saved conversations are unavailable while session persistence is disabled."
        )
        XCTAssertEqual(
            AgentTranscriptPanePresentation.UnavailableReason.workspaceUnavailable.message,
            "This conversation’s workspace is unavailable."
        )
    }

    /// §4.5: a settled, unowned workspace whose selected tab has an explicit saved binding is unavailable
    /// (no Retry), never an indefinite spinner and never fresh welcome.
    func testSettledUnownedSavedSelectionIsUnavailableWithoutRetry() {
        let unowned = AgentTranscriptPaneTarget(
            owner: .settledUnowned(workspaceID: workspaceID, hasSelectedSavedBinding: true),
            tabID: tabID,
            sessionActivationGeneration: 1,
            scope: nil
        )

        XCTAssertEqual(resolve(target: unowned), .unavailable(.workspaceUnavailable, retry: nil))
    }

    /// §4.5: with no existing status visible, the running/waiting pane shows Starting… or Waiting for input…
    /// from current run facts; an existing indicator or card is never duplicated.
    func testRunningOrWaitingFallbackCopy() {
        XCTAssertEqual(
            AgentTranscriptPanePresentation.runningOrWaitingFallback(
                isWaitingForInput: false, isRunIndicatorVisible: false, isInteractionCardVisible: false
            ),
            "Starting\u{2026}"
        )
        XCTAssertEqual(
            AgentTranscriptPanePresentation.runningOrWaitingFallback(
                isWaitingForInput: true, isRunIndicatorVisible: false, isInteractionCardVisible: false
            ),
            "Waiting for input\u{2026}"
        )
        XCTAssertNil(AgentTranscriptPanePresentation.runningOrWaitingFallback(
            isWaitingForInput: false, isRunIndicatorVisible: true, isInteractionCardVisible: false
        ))
        XCTAssertNil(AgentTranscriptPanePresentation.runningOrWaitingFallback(
            isWaitingForInput: true, isRunIndicatorVisible: false, isInteractionCardVisible: true
        ))
    }

    // MARK: - Preservation controls (already-correct precedence; green on first run)

    /// §4.1: a load failure within the same binding scope does not invalidate current content.
    func testCurrentContentSurvivesSavedLoadFailureWithinSameScope() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: true),
            record: savedSettledRecord(scope, .loadFailed)
        )

        XCTAssertEqual(presentation, .transcript)
    }

    /// §4.4 row 2: partial/unsaved rows stay visible during a load.
    func testPartialRowsDuringSavedLoadArePresentedAsTranscript() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: true),
            record: savedLoadingRecord(scope)
        )

        XCTAssertEqual(presentation, .transcript)
    }

    /// §4.4 row 1: rows from a different session object on the same tab are not shown.
    func testContentFromDifferentSessionObjectIsNotPresented() {
        let otherSession = SessionObject()
        let scope = savedScope
        let otherObjectScope = AgentSessionPresentationScope(
            owner: owner,
            tabID: tabID,
            sessionIdentity: ObjectIdentifier(otherSession),
            binding: scope.binding,
            bindingTransitionGeneration: scope.bindingTransitionGeneration
        )
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: otherObjectScope, hasUsableContent: true),
            record: savedLoadingRecord(scope)
        )

        XCTAssertEqual(presentation, .restoring)
    }

    /// Rejected transition currency does not replace the committed content identity.
    func testContentFromEarlierBindingTransitionRemainsVisible() {
        let scope = savedScope
        let earlierTransition = AgentSessionPresentationScope(
            owner: owner,
            tabID: tabID,
            sessionIdentity: scope.sessionIdentity,
            binding: scope.binding,
            bindingTransitionGeneration: 0
        )
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: earlierTransition, hasUsableContent: true),
            record: savedLoadingRecord(scope)
        )

        XCTAssertEqual(presentation, .transcript)
        XCTAssertEqual(resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: earlierTransition, hasUsableContent: false, hasArchivedHistory: true),
            record: savedLoadingRecord(scope)
        ), .transcript)
        // Empty projections still need exact operation currency to authorize welcome.
        XCTAssertEqual(resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: earlierTransition, hasUsableContent: false),
            record: savedSettledRecord(scope, .payloadApplied)
        ), .restoring)
    }

    /// §4.4 row 3: a run belonging to the previous incarnation is not the current run.
    func testRunFromPreviousIncarnationIsNotPresentedAsRunning() {
        let current = reboundSavedScope
        let presentation = resolve(
            target: target(scope: current),
            content: AgentTranscriptPaneContentFacts(scope: current, hasUsableContent: false),
            liveRunScope: savedScope,
            record: savedLoadingRecord(current)
        )

        XCTAssertEqual(presentation, .restoring)
    }

    /// §4.4 row 3 over row 8: a current run without rows wins over a settled failure.
    func testCurrentRunWithoutRowsWinsOverSettledFailure() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            liveRunScope: scope,
            record: savedSettledRecord(scope, .loadFailed)
        )

        XCTAssertEqual(presentation, .runningOrWaiting)
    }

    /// §4.4 row 2 over row 4: usable current rows are shown while discovery is pending.
    func testUsableContentWinsOverPendingDiscovery() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: true),
            isDiscoveryPending: true,
            record: savedLoadingRecord(scope)
        )

        XCTAssertEqual(presentation, .transcript)
    }

    /// §4.4 row 5: a fresh chat that allocated a binding but is not durable yet is welcome.
    func testLocalFirstSendUsesCurrentBindingAcrossStaleHistoryAndDiscovery() {
        let scope = reboundSavedScope
        let local = AgentTranscriptPanePresentation.LocalConversation(scope: scope, origin: .createdBinding, isSendingFirstMessage: true)
        XCTAssertEqual(resolve(
            target: target(scope: scope), localConversation: local,
            isDiscoveryPending: true, record: savedLoadingRecord(savedScope)
        ), .sendingFirstMessage)
        XCTAssertEqual(resolve(
            target: target(scope: savedScope), localConversation: local, record: savedLoadingRecord(savedScope)
        ), .restoring)
    }

    func testFreshBoundUndurableChatIsWelcome() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            localConversation: .init(scope: scope, origin: .createdBinding, isSendingFirstMessage: false)
        )

        XCTAssertEqual(presentation, .welcome)
    }

    /// §4.4 row 5: a fresh chat's cold-load missing outcome is not a saved failure.
    func testCurrentCreationProofWinsOverSavedFailure() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            localConversation: .init(scope: scope, origin: .createdBinding, isSendingFirstMessage: false),
            record: savedSettledRecord(scope, .missingPayload)
        )

        XCTAssertEqual(presentation, .welcome)
    }

    /// §4.2/§4.4 row 5: completed discovery with no binding is settled-unbound, i.e. welcome.
    func testSettledUnboundTabIsWelcome() {
        let unbound = AgentSessionPresentationScope(
            owner: owner,
            tabID: tabID,
            sessionIdentity: ObjectIdentifier(session),
            binding: nil,
            bindingTransitionGeneration: 0
        )
        XCTAssertEqual(resolve(target: target(scope: unbound)), .welcome)
        XCTAssertEqual(resolve(target: target(scope: nil)), .welcome)
    }

    /// §4.4 row 11: settled no-workspace and no-selection targets are ordinary welcome.
    func testSettledNoWorkspaceAndNoSelectionAreWelcome() {
        let noWorkspace = AgentTranscriptPaneTarget(
            owner: .noWorkspace,
            tabID: nil,
            sessionActivationGeneration: 3,
            scope: nil
        )
        let noSelection = AgentTranscriptPaneTarget(
            owner: .owner(owner),
            tabID: nil,
            sessionActivationGeneration: 3,
            scope: nil
        )

        XCTAssertEqual(resolve(target: noWorkspace), .welcome)
        XCTAssertEqual(resolve(target: noSelection), .welcome)
    }

    /// §4.4 row 7: an applied payload whose current empty projection committed is genuinely empty.
    func testAppliedPayloadWithCommittedEmptyProjectionIsWelcome() {
        let scope = savedScope
        let presentation = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            record: savedSettledRecord(scope, .payloadApplied)
        )

        XCTAssertEqual(presentation, .welcome)
    }

    /// §4.3 source superseded: reclassify from current local facts (content, run, committed emptiness).
    func testSourceSupersededReclassifiesFromCurrentLocalFacts() {
        let scope = savedScope
        let superseded = savedSettledRecord(scope, .sourceRevisionSuperseded)

        let withLocalContent = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: true),
            record: superseded
        )
        let withCurrentRun = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            liveRunScope: scope,
            record: superseded
        )
        let withCommittedEmptiness = resolve(
            target: target(scope: scope),
            content: AgentTranscriptPaneContentFacts(scope: scope, hasUsableContent: false),
            record: superseded
        )

        XCTAssertEqual(withLocalContent, .transcript, "nonempty local content")
        XCTAssertEqual(withCurrentRun, .runningOrWaiting, "current run")
        XCTAssertEqual(withCommittedEmptiness, .welcome, "committed intentional emptiness")
    }
}

// MARK: - Shared real-restoration fixtures (used by the lifecycle and snapshot publication suites)

/// The synchronous cancellation handler can run off actor; every shared field is lock protected.
private final class RestorationFixtureCancellationTrace: Sendable {
    struct Cancellation {
        let phase: String
        let stack: [String]
    }

    private struct State {
        var phase = "setup"
        var cancellation: Cancellation?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setPhase(_ phase: String) {
        state.withLock { $0.phase = phase }
    }

    func recordCancellation() {
        let phase = state.withLock { $0.phase }
        let cancellation = Cancellation(phase: phase, stack: Thread.callStackSymbols)
        state.withLock {
            if $0.cancellation == nil { $0.cancellation = cancellation }
        }
    }

    var cancellation: Cancellation? {
        state.withLock { $0.cancellation }
    }
}

/// Failure-only provenance for #1382; timings are observations, not deadlines or assertions.
@MainActor
private final class RestorationFixtureFailureTrace {
    let cancellationTrace = RestorationFixtureCancellationTrace()
    var invocationID = "not-created"
    var pendingSaveDebounceCountBeforeClose: Int?
    private let clock = ContinuousClock()
    private var phaseStarted = ContinuousClock.now
    private var elapsedPhases: [String] = []
    var phase = "setup" {
        didSet {
            let now = clock.now
            elapsedPhases.append("\(oldValue)=\(phaseStarted.duration(to: now))")
            phaseStarted = now
            cancellationTrace.setPhase(phase)
            observeCallerCancellation()
        }
    }

    private var firstErrorPhase: String?
    private var firstErrorCallerCancelled: Bool?
    private var firstObservedCancelledPhase: String?

    init() {
        observeCallerCancellation()
    }

    static func shouldDiagnose(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        return !(error is XCTSkip) && (error as NSError).domain != XCTestErrorDomain
    }

    private func observeCallerCancellation() {
        if Task.isCancelled, firstObservedCancelledPhase == nil {
            firstObservedCancelledPhase = phase
        }
    }

    func noteRetainedError() {
        observeCallerCancellation()
        guard firstErrorPhase == nil else { return }
        firstErrorPhase = phase
        firstErrorCallerCancelled = Task.isCancelled
    }

    func failureMessage(for error: Error) -> String {
        observeCallerCancellation()
        let cancelledAtCatch = firstErrorCallerCancelled.map { String($0) } ?? "not-retained"
        let timings = elapsedPhases + ["\(phase)=\(phaseStarted.duration(to: clock.now))"]
        let cancellation = cancellationTrace.cancellation
        let stack = cancellation?.stack.joined(separator: "\n") ?? "not-observed"
        return """
        Restoration fixture failure (#1382), invocation=\(invocationID)
        phase=\(phase), firstErrorPhase=\(firstErrorPhase ?? "not-retained")
        phaseElapsed: \(timings.joined(separator: ", "))
        cancelledAtCatch=\(cancelledAtCatch), cancelledNow=\(Task.isCancelled)
        firstObservedCancelledPhase=\(firstObservedCancelledPhase ?? "not-observed")
        cancellationHandlerPhase=\(cancellation?.phase ?? "not-observed")
        pendingSaveDebounceCountBeforeClose=\(pendingSaveDebounceCountBeforeClose.map { String($0) } ?? "not-reached")
        errorType=\(String(reflecting: type(of: error))), error=\(String(reflecting: error))
        cancellationStack (pre-cancelled entry may show handler installation):
        \(stack)
        """
    }
}

private actor PrepareGate {
    private var entryCount = 0
    private var isOpen = false
    private var holdLimit = Int.max
    private var entryWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    /// Held preparations in arrival order.
    private var held: [CheckedContinuation<Void, Error>] = []

    func hold() async throws {
        entryCount += 1
        let ready = entryWaiters.filter { $0.count <= entryCount }
        entryWaiters.removeAll { $0.count <= entryCount }
        ready.forEach { $0.continuation.resume() }
        guard !isOpen, entryCount <= holdLimit else { return }
        try await withCheckedThrowingContinuation { held.append($0) }
    }

    /// Later preparations pass straight through (fixture control only).
    func holdOnlyFirst() {
        holdLimit = 1
    }

    /// Releases only the earliest held preparation.
    func releaseNext() {
        guard !held.isEmpty else { return }
        held.removeFirst().resume()
    }

    /// Waits until the real preparation boundary has been reached `count` times.
    func waitUntilEntered(count: Int = 1) async {
        guard entryCount < count else { return }
        await withCheckedContinuation { entryWaiters.append((count, $0)) }
    }

    var entries: Int {
        entryCount
    }

    /// Holds the next preparation again (fixture control only).
    func rearm() {
        isOpen = false
    }

    /// Fails the currently held prepare with `error` (exercises the loader's real catch path).
    func fail(_ error: Error) {
        guard !held.isEmpty else { return }
        held.removeFirst().resume(throwing: error)
    }

    /// Opens permanently, so a cancelled or late prepare can never stay suspended.
    func open() {
        isOpen = true
        let waiting = held
        held.removeAll()
        waiting.forEach { $0.resume() }
    }
}

/// Records actual `onTabChanged` activation-task completions via the passive DEBUG hook.
private final class ActivationCompletions {
    private var completed: Set<String> = []
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var firstGenerationByTab: [UUID: Int] = [:]
    private var firstWaiters: [UUID: CheckedContinuation<Int, Never>] = [:]

    func record(tabID: UUID, generation: Int) {
        let key = "\(tabID)#\(generation)"
        completed.insert(key)
        waiters.removeValue(forKey: key)?.resume()
        if firstGenerationByTab[tabID] == nil {
            firstGenerationByTab[tabID] = generation
            firstWaiters.removeValue(forKey: tabID)?.resume(returning: generation)
        }
    }

    /// The first actual activation continuation to finish for `tabID`, whatever generation it ran under.
    @MainActor
    func waitForFirst(tabID: UUID) async -> Int {
        if let generation = firstGenerationByTab[tabID] { return generation }
        return await withCheckedContinuation { firstWaiters[tabID] = $0 }
    }

    @MainActor
    func wait(tabID: UUID, generation: Int) async {
        let key = "\(tabID)#\(generation)"
        guard !completed.contains(key) else { return }
        await withCheckedContinuation { waiters[key] = $0 }
    }
}

private struct Fixture {
    let completions: ActivationCompletions
    let viewModel: AgentModeViewModel
    let manager: WorkspaceManagerViewModel
    let tabID: UUID
    let sessionID: UUID
    let gate: PrepareGate
}

private struct RealObserverFixture {
    let viewModel: AgentModeViewModel
    let manager: WorkspaceManagerViewModel
    let prompt: PromptViewModel
    let workspace: WorkspaceModel
    let tabID: UUID
    let sessionID: UUID
    let gate: PrepareGate
    let completions: ActivationCompletions
}

@MainActor
private extension XCTestCase {
    func withSavedSelectedTab(
        bound: Bool = true,
        suppressPersistence: Bool = false,
        additionalTabs: [ComposeTabState] = [],
        beforeSwitch: ((AgentModeViewModel) -> Void)? = nil,
        _ body: (Fixture) async throws -> Void
    ) async throws {
        let sandbox = try WorkspaceTestProcessSandbox.validate()
        let root = sandbox.appendingPathComponent("restoration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dataService = AgentSessionDataService.shared
        await dataService.test_setWorkspaceRootOverride(root)
        let gate = PrepareGate()
        let tabID = UUID()
        let sessionID = UUID()
        await dataService.test_setAfterHydrationPrepareHook { preparedSessionID in
            guard preparedSessionID == sessionID else { return }
            try await gate.hold()
        }
        let viewModel = AgentModeViewModel(
            testWindowID: 1112,
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        if suppressPersistence {
            viewModel.test_setSuppressesAgentSessionPersistence(true)
        }
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel,
            tabID: tabID,
            name: "Restoration"
        )
        var workspace = manager.workspaces[0]
        workspace.composeTabs = [ComposeTabState(id: tabID, name: "Saved", activeAgentSessionID: bound ? sessionID : nil)] + additionalTabs
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        let completions = ActivationCompletions()
        viewModel.test_afterTabActivationContinuation = { tabID, generation in
            completions.record(tabID: tabID, generation: generation)
        }
        beforeSwitch?(viewModel)
        var firstError: Error?
        do {
            await viewModel.handleWorkspaceSwitch(workspace)
            try await body(Fixture(
                completions: completions,
                viewModel: viewModel,
                manager: manager,
                tabID: tabID,
                sessionID: sessionID,
                gate: gate
            ))
        } catch {
            firstError = error
        }
        // Teardown order: real loader tasks unwind before the window closes, and shared
        // DataService state is reset only after nothing can still reach it.
        let pendingLoads = viewModel.sessions.values.compactMap(\.persistedLoadTask)
        pendingLoads.forEach { $0.cancel() }
        await gate.open()
        for task in pendingLoads {
            await task.value
        }
        await viewModel.test_waitForSessionListCacheRefresh()
        do {
            try await viewModel.test_drainWorkspaceSwitchBackgroundCleanup()
        } catch {
            firstError = firstError ?? error
        }
        await viewModel.test_retireAndCancelFixture()
        await viewModel.test_drainSessionPersistenceAfterWindowClose()
        // Reset only after every producer/index/activation path has drained.
        viewModel.test_setSuppressesAgentSessionPersistence(nil)
        viewModel.test_afterTabActivationContinuation = nil
        await dataService.test_setAfterHydrationPrepareHook(nil)
        await dataService.test_setWorkspaceRootOverride(nil)
        do {
            try FileManager.default.removeItem(at: root)
        } catch {
            firstError = firstError ?? error
        }
        if let firstError {
            throw firstError
        }
    }

    func withRealObserverSavedTab(bound: Bool = true, _ body: (RealObserverFixture) async throws -> Void) async throws {
        // Sandbox/XCTest setup failures already have their own attribution, not #1382 provenance.
        let sandbox = try WorkspaceTestProcessSandbox.validate()
        let trace = RestorationFixtureFailureTrace()
        let cancellationTrace = trace.cancellationTrace
        do {
            try await withTaskCancellationHandler {
                try await performWithRealObserverSavedTab(sandbox: sandbox, bound: bound, trace: trace, body)
            } onCancel: {
                cancellationTrace.recordCancellation()
            }
        } catch {
            // Keep skips and framework assertions untouched; preserve every original error identity.
            if RestorationFixtureFailureTrace.shouldDiagnose(error) {
                XCTFail(trace.failureMessage(for: error))
            }
            throw error
        }
    }

    func performWithRealObserverSavedTab(
        sandbox: URL,
        bound: Bool,
        trace: RestorationFixtureFailureTrace,
        _ body: (RealObserverFixture) async throws -> Void
    ) async throws {
        let root = sandbox.appendingPathComponent("restoration-observer-\(UUID().uuidString)", isDirectory: true)
        trace.invocationID = root.lastPathComponent
        trace.phase = "create-root"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dataService = AgentSessionDataService.shared
        trace.phase = "install-root-override"
        await dataService.test_setWorkspaceRootOverride(root)
        let gate = PrepareGate()
        let tabID = UUID()
        let sessionID = UUID()
        trace.phase = "install-hydration-hook"
        await dataService.test_setAfterHydrationPrepareHook { preparedSessionID in
            guard preparedSessionID == sessionID else { return }
            try await gate.hold()
        }
        let viewModel = AgentModeViewModel(
            testWindowID: -1,
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: viewModel, tabID: tabID, name: "Restored")
        let prompt = manager.promptViewModel
        var workspace = manager.workspaces[0]
        workspace.composeTabs = [ComposeTabState(id: tabID, name: "Saved", activeAgentSessionID: bound ? sessionID : nil)]
        workspace.activeComposeTabID = tabID
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        viewModel.test_setCurrentTabIDOverride(nil)
        viewModel.promptManager = prompt
        viewModel.test_setupObservers()
        let completions = ActivationCompletions()
        viewModel.test_afterTabActivationContinuation = { tabID, generation in
            completions.record(tabID: tabID, generation: generation)
        }
        var firstError: Error?
        trace.phase = "body"
        do {
            try await body(RealObserverFixture(
                viewModel: viewModel,
                manager: manager,
                prompt: prompt,
                workspace: workspace,
                tabID: tabID,
                sessionID: sessionID,
                gate: gate,
                completions: completions
            ))
        } catch {
            trace.noteRetainedError()
            firstError = error
        }
        trace.phase = "cancel-loads"
        let pendingLoads = viewModel.sessions.values.compactMap(\.persistedLoadTask)
        pendingLoads.forEach { $0.cancel() }
        trace.phase = "open-gate"
        await gate.open()
        trace.phase = "join-loads"
        for task in pendingLoads {
            await task.value
        }
        trace.phase = "join-cache-refresh"
        await viewModel.test_waitForSessionListCacheRefresh()
        trace.phase = "drain-cleanup"
        do {
            try await viewModel.test_drainWorkspaceSwitchBackgroundCleanup()
        } catch {
            trace.noteRetainedError()
            firstError = firstError ?? error
        }
        // This counts debounce handles only, not pending workspace-listener flush tasks.
        trace.pendingSaveDebounceCountBeforeClose = viewModel.sessions.values.compactMap(\.saveDebounceTask).count
        trace.phase = "close-agent-mode"
        await viewModel.test_retireAndCancelFixture()
        trace.phase = "drain-session-persistence"
        await viewModel.test_drainSessionPersistenceAfterWindowClose()
        viewModel.test_afterTabActivationContinuation = nil
        viewModel.test_afterWorkspaceSwitchAdoptionQueued = nil
        viewModel.test_afterWorkspaceSwitchAdoptionCompleted = nil
        trace.phase = "reset-hydration-hook"
        await dataService.test_setAfterHydrationPrepareHook(nil)
        trace.phase = "reset-root-override"
        await dataService.test_setWorkspaceRootOverride(nil)
        trace.phase = "remove-root"
        do {
            try FileManager.default.removeItem(at: root)
        } catch {
            trace.noteRetainedError()
            firstError = firstError ?? error
        }
        trace.phase = "lifetime-fence"
        withExtendedLifetime((manager, prompt)) {}
        trace.phase = "rethrow-retained-error"
        if let firstError {
            throw firstError
        }
        trace.phase = "return"
    }
}

/// Real restoration lifecycle: workspace switch → Agent Mode activation → actual persisted loader,
/// observed at `makeTranscriptUISnapshot` → `AgentTranscriptUIStore.update(_:)` (§4.2–4.6).
@MainActor
final class AgentTranscriptRestorationLifecycleTests: XCTestCase {
    // Deterministic passive gate for the real hydration-preparation boundary.

    /// A saved selected conversation whose payload is still being prepared is restoring, never welcome.
    func testSelectedSavedConversationWhilePayloadPreparesPublishesRestoring() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()

            XCTAssertEqual(fixture.manager.activeWorkspaceID, fixture.manager.workspaces.first?.id, "fixture workspace active")
            XCTAssertNotNil(fixture.viewModel.currentPaneOwner, "fixture owner installed")
            XCTAssertEqual(
                fixture.viewModel.sessions[fixture.tabID]?.persistentSessionBindingIdentity?.sessionID,
                fixture.sessionID,
                "fixture session bound"
            )
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .restoring)
        }
    }

    /// A saved selected conversation whose payload is missing is explicit and retryable, never welcome.
    func testSelectedSavedConversationWithMissingPayloadIsUnavailableWithRetry() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)

            await fixture.gate.open()
            await loadTask.value

            guard case let .unavailable(.missing, retry) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("expected missing, got \(fixture.viewModel.ui.transcript.snapshot.panePresentation)")
            }
            XCTAssertEqual(retry?.target.tabID, fixture.tabID)
            XCTAssertEqual(retry?.target.scope?.binding?.sessionID, fixture.sessionID)
        }
    }

    private struct InjectedLoadFailure: Error {}

    /// A saved selected conversation whose payload fails to load is explicit, distinct and retryable.
    func testSelectedSavedConversationWhoseLoadFailsIsUnavailableWithRetry() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)

            await fixture.gate.fail(InjectedLoadFailure())
            await loadTask.value

            guard case let .unavailable(.loadFailed, retry) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("expected loadFailed, got \(fixture.viewModel.ui.transcript.snapshot.panePresentation)")
            }
            XCTAssertEqual(retry?.target.tabID, fixture.tabID)
        }
    }

    /// §4.3: cancellation is checked before a nil payload; a cancelled current attempt with no
    /// successor is interrupted, never "missing", and does not newly latch completion.
    func testCancelledCurrentSavedLoadIsInterruptedNotMissing() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)

            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value

            guard case .unavailable(.interrupted, _) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("expected interrupted, got \(fixture.viewModel.ui.transcript.snapshot.panePresentation)")
            }
            XCTAssertFalse(session.hasLoadedPersistedState, "cancellation must not newly latch completion")
            XCTAssertNil(session.qualifiedRestorationReadiness.terminalFailure, "no missing/failed proof")
        }
    }

    /// §4.4 row 7: a saved conversation that is genuinely empty is welcome only after its payload
    /// applied and the current projection committed.
    func testSavedEmptyConversationIsWelcomeAfterPayloadApplies() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date()),
                for: workspace
            )
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .restoring)

            await fixture.gate.open()
            await loadTask.value
            // The scope's projection commits through the actual activation continuation.
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertTrue(fixture.viewModel.sessions[fixture.tabID]?.qualifiedRestorationReadiness.isAuthoritative == true)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome)
        }
    }

    /// §4.3 source superseded: a local mutation during preparation keeps local items, and the pane
    /// reclassifies from the current local projection (here: usable content), not the disk result.
    func testLocalMutationDuringPreparationReclassifiesFromLocalProjection() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            let persistedItemID = UUID()
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            saved.items = [AgentChatItemPersist(
                from: AgentChatItem(id: persistedItemID, timestamp: Date(), kind: .user, text: "Persisted on disk")
            )]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            let localItem = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Sent while restoring")

            session.appendItem(localItem)
            await fixture.gate.open()
            await loadTask.value

            XCTAssertEqual(
                session.qualifiedRestorationReadiness.terminalFailure,
                .sourceRevisionSuperseded,
                "a real payload whose source changed during preparation settles source-superseded"
            )
            XCTAssertEqual(session.items.map(\.id), [localItem.id], "local items kept; disk payload not applied")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript)
        }
    }

    func testHydrationCannotApplyOrSettleAReplacedPresentationAttempt() async throws {
        enum Outcome: CaseIterable {
            case payload, localDrift, readFailureWithLocalDrift
        }
        for outcome in Outcome.allCases {
            try await withSavedSelectedTab { fixture in
                let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
                _ = try await AgentSessionDataService.shared.saveAgentSession(
                    AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date()), for: workspace
                )
                fixture.viewModel.setAgentModeActive(true)
                let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
                await fixture.gate.waitUntilEntered()
                // Let the sidebar index resume join the original loader while it is still held.
                await fixture.viewModel.test_waitForSessionListCacheRefresh()
                let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
                let loading = try XCTUnwrap(session.persistedLoadTask)
                guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                    workspaceID: workspace.id, sessionID: fixture.sessionID
                ) else { return XCTFail("Fixture must own its writer") }
                let original = try XCTUnwrap(fixture.viewModel.transcriptRestoration.record(for: session.tabID)?.attempt)
                if outcome != .payload {
                    session.setItemsSilently([.init(kind: .user, text: "Local replacement", sequenceIndex: 0)], reason: .persistedSessionHydration)
                }
                let replacement = try XCTUnwrap(fixture.viewModel.test_replacePersistedLoadPresentationAttempt(for: session))
                XCTAssertNotEqual(replacement.attemptID, original.attemptID)
                XCTAssertTrue(writer.isCurrent, "The presentation gate must be independent of writer loss")
                if outcome == .readFailureWithLocalDrift {
                    await fixture.gate.fail(CocoaError(.fileReadCorruptFile))
                } else {
                    await fixture.gate.open()
                }
                await loading.value
                await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
                XCTAssertFalse(session.hasLoadedPersistedState)
                guard case .pending = session.qualifiedRestorationReadiness else { return XCTFail("Obsolete presentation cannot publish a proof") }
                XCTAssertEqual(session.items.map(\.text), outcome == .payload ? [] : ["Local replacement"])
                guard case let .loading(current)? = fixture.viewModel.transcriptRestoration.record(for: session.tabID)?.phase else {
                    return XCTFail("Old producer settled the replacement presentation")
                }
                XCTAssertEqual(current, replacement)
                XCTAssertTrue(writer.isCurrent)
            }
        }
    }

    /// §4.3/§4.4: a cancelled current attempt first reclassifies current local facts. Usable local
    /// content is presented as transcript, without newly latching completion or recording proof.
    func testCancelledCurrentLoadWithLocalContentPresentsTranscriptWithoutLatchOrProof() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date()),
                for: workspace
            )
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)

            let localItem = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Sent while restoring")
            session.appendItem(localItem)
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value
            // Final state after the actual activation continuation, not the immediate loader frame.
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertEqual(session.items.map(\.id), [localItem.id], "local item preserved")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript)
            XCTAssertFalse(session.hasLoadedPersistedState, "cancellation must not newly latch completion")
            XCTAssertNil(session.qualifiedRestorationReadiness.terminalFailure, "no proof from a cancelled loader")

            let refreshes: [(String, @MainActor () -> Void)] = [
                ("full UI refresh", { fixture.viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true) }),
                ("unchanged full UI refresh", { fixture.viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true) }),
                ("binding application", { fixture.viewModel.applySessionToBindings(session) })
            ]
            for (name, refresh) in refreshes {
                // Urgent refresh drains the real full-refresh path synchronously. No scheduler wait
                // or hydration retry can repair the result before these assertions observe it.
                refresh()
                let snapshot = fixture.viewModel.ui.transcript.snapshot
                XCTAssertEqual(snapshot.panePresentation, .transcript, name)
                XCTAssertEqual(snapshot.presentation.workingRows.map(\.id), [localItem.id], name)
                XCTAssertEqual(session.items.map(\.id), [localItem.id], name)
                XCTAssertFalse(snapshot.isHydrated, name)
                XCTAssertFalse(session.hasLoadedPersistedState, name)
                XCTAssertNil(session.qualifiedRestorationReadiness.terminalFailure, name)
                XCTAssertNil(session.authoritativeHydratedBinding, name)
                XCTAssertNil(session.authoritativeHydratedBindingTransitionGeneration, name)
            }
        }
    }

    func testCancelledLocalContentRefreshDoesNotCrossTabOrBindingScope() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            let localItem = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Retained local content")
            session.appendItem(localItem)
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript)

            let otherTabID = UUID()
            fixture.viewModel.test_setCurrentTabIDOverride(otherTabID)
            fixture.viewModel.test_publishLoadingTranscriptPresentation(tabID: otherTabID)
            let otherSnapshot = fixture.viewModel.ui.transcript.snapshot
            fixture.viewModel.updateBindingsFromSession(session)
            fixture.viewModel.applySessionToBindings(session)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot, otherSnapshot, "an inactive tab cannot publish its retained rows")

            fixture.viewModel.test_setCurrentTabIDOverride(fixture.tabID)
            let replacementID = UUID()
            let replacement = try XCTUnwrap(fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: replacementID,
                on: session,
                updateWorkspaceMetadata: true
            ))
            XCTAssertEqual(replacement.sessionID, replacementID)
            XCTAssertEqual(session.items.map(\.id), [localItem.id], "old source rows still exist and must not qualify the new binding")

            fixture.viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true)
            fixture.viewModel.applySessionToBindings(session)
            let replacementSnapshot = fixture.viewModel.ui.transcript.snapshot
            XCTAssertEqual(replacementSnapshot.panePresentation, .resolving)
            XCTAssertEqual(replacementSnapshot.paneTarget.scope?.binding, replacement)
            XCTAssertTrue(replacementSnapshot.presentation.workingRows.isEmpty)
            XCTAssertTrue(replacementSnapshot.presentation.visibleRows.isEmpty)
            XCTAssertFalse(replacementSnapshot.isHydrated)
            XCTAssertFalse(session.hasLoadedPersistedState)
            XCTAssertNil(session.qualifiedRestorationReadiness.terminalFailure)
        }
    }

    /// §4.3/§4.5 forced re-entry: re-presenting a tab whose cancelled load left newer local content must
    /// not automatically retry disk and overwrite those local items.
    func testReactivationAfterCancelledLoadWithLocalContentDoesNotOverwriteLocalItems() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            saved.items = [AgentChatItemPersist(
                from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Persisted on disk")
            )]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let firstLoad = try XCTUnwrap(session.persistedLoadTask)
            let heldAttempt = try XCTUnwrap(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt)
            let localItem = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Sent while restoring")
            session.appendItem(localItem)
            let attemptAfterAppend = fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt
            fixture.viewModel.cancelPersistedLoad(for: session)
            let attemptAfterCancel = fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt
            await fixture.gate.open()
            await firstLoad.value
            let attemptAfterUnwind = fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt
            let entriesAfterUnwind = await fixture.gate.entries
            XCTAssertEqual(
                attemptAfterUnwind?.attemptID,
                heldAttempt.attemptID,
                "attempt identity: held=\(heldAttempt.attemptID)/rev\(heldAttempt.sourceItemsRevision) "
                    + "afterAppend=\(String(describing: attemptAfterAppend?.attemptID))/rev\(String(describing: attemptAfterAppend?.sourceItemsRevision)) "
                    + "afterCancel=\(String(describing: attemptAfterCancel?.attemptID)) "
                    + "afterUnwind=\(String(describing: attemptAfterUnwind?.attemptID))/rev\(String(describing: attemptAfterUnwind?.sourceItemsRevision)) "
                    + "liveTask=\(session.persistedLoadTask != nil) entries=\(entriesAfterUnwind)"
            )
            await fixture.gate.rearm()
            let settledPhase = fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.phase
            if case .settled(_, .cancelled) = settledPhase {} else {
                let recordAttemptID: UUID? = if case let .loading(attempt) = settledPhase { attempt.attemptID } else { nil }
                XCTFail(
                    "precondition: cancelled load settled; recordLoadingAttempt=\(String(describing: recordAttemptID)) "
                        + "currentAttempt=\(String(describing: fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.attemptID)) "
                        + "pendingLoadTask=\(session.persistedLoadTask != nil) "
                        + "pane=\(fixture.viewModel.ui.transcript.snapshot.panePresentation) "
                        + "presentedRows=\(fixture.viewModel.activeTranscriptPresentation.workingRows.map(\.id)) "
                        + "revision=\(session.sourceItemsRevision) currentTab=\(String(describing: fixture.viewModel.currentTabID == fixture.tabID)) "
                        + "owner=\(fixture.viewModel.currentPaneOwner != nil)"
                )
            }
            XCTAssertFalse(session.hasLoadedPersistedState, "precondition: no latch")

            fixture.viewModel.setAgentModeActive(false)
            fixture.viewModel.setAgentModeActive(true)
            let scheduledReload = fixture.viewModel.activeSessionLoadInProgressTabID == fixture.tabID
            if scheduledReload {
                await fixture.gate.waitUntilEntered(count: 2)
                let reload = fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask
                await fixture.gate.open()
                await reload?.value
            }

            XCTAssertFalse(scheduledReload, "no automatic disk retry after newer local content")
            XCTAssertEqual(session.items.map(\.id), [localItem.id], "local items are not overwritten")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript)
        }
    }
}

/// §4.3 attempt-owned cleanup: an old attempt's unwind cannot clear its successor's loader task.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testOldAttemptUnwindDoesNotClearSuccessorLoadTaskAfterRebind() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let oldLoad = try XCTUnwrap(session.persistedLoadTask)

            // Real rebind to a new incarnation (new scope), then admit its load through the real entry.
            fixture.viewModel.cancelPersistedLoad(for: session)
            let workspaceID = try XCTUnwrap(session.persistentSessionBindingIdentity?.workspaceID)
            _ = session.beginPersistentBindingTransition()
            session.installPersistentSessionBinding(.init(
                tabID: session.tabID, sessionID: fixture.sessionID, workspaceID: workspaceID
            ))
            guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                workspaceID: workspaceID, sessionID: fixture.sessionID
            ) else { return XCTFail("The successor must be a scoped hydration owner") }
            XCTAssertTrue(writer.session === session)
            let successorCall = Task { await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID) }
            await fixture.gate.waitUntilEntered(count: 2)
            let successorLoad = try XCTUnwrap(session.persistedLoadTask)

            await fixture.gate.releaseNext()
            await oldLoad.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertTrue(session.persistedLoadTask == successorLoad, "successor's loader task survives the old unwind")
            await fixture.gate.open()
            _ = await successorCall.value
        }
    }
}

/// §4.3/§4.5: no automatic successor is minted while the current attempt's producer is unwinding.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testAutomaticLoadDoesNotAdmitSuccessorWhileCurrentAttemptUnwinds() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            saved.items = [AgentChatItemPersist(
                from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Persisted on disk")
            )]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
            await fixture.gate.holdOnlyFirst()
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let heldAttempt = try XCTUnwrap(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt)
            let localItem = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Sent while restoring")
            session.appendItem(localItem)
            fixture.viewModel.cancelPersistedLoad(for: session)

            // Automatic loader entry while the cancelled producer is still held at preparation.
            _ = await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID)

            XCTAssertEqual(
                fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.attemptID,
                heldAttempt.attemptID,
                "no successor attempt minted while the current attempt unwinds"
            )
            let entries = await fixture.gate.entries
            XCTAssertEqual(entries, 1, "no second disk preparation")
            XCTAssertEqual(session.items.map(\.id), [localItem.id], "local items are not overwritten")
        }
    }
}

/// §4.3: after a cancelled load settled with newer local content, automatic loaders never retry disk.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testAutomaticLoadAfterCancelledLocalDriftSettlesDoesNotRetryDisk() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            saved.items = [AgentChatItemPersist(
                from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Persisted on disk")
            )]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
            await fixture.gate.holdOnlyFirst()
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let cancelledLoad = try XCTUnwrap(session.persistedLoadTask)
            let heldAttempt = try XCTUnwrap(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt)
            let localItem = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Sent while restoring")
            session.appendItem(localItem)
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.releaseNext()
            await cancelledLoad.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            _ = await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID)

            XCTAssertEqual(
                fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.attemptID,
                heldAttempt.attemptID,
                "no automatic successor after the cancelled attempt settled"
            )
            let entries = await fixture.gate.entries
            XCTAssertEqual(entries, 1, "no automatic disk retry")
            XCTAssertEqual(session.items.map(\.id), [localItem.id], "local items are not overwritten")
            XCTAssertFalse(session.hasLoadedPersistedState, "no completion latch")
        }
    }
}

/// §4.3/§5.5: a prepare that throws after revision-only source drift still settles its current attempt
/// from the local projection; it must never strand the pane or the sidebar join in loading.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testThrownPrepareAfterSourceDriftSettlesFromLocalProjection() async throws {
        try await withSavedSelectedTab { fixture in
            await fixture.gate.holdOnlyFirst()
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            let localItem = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Sent while restoring")
            session.appendItem(localItem)
            await fixture.gate.fail(InjectedLoadFailure())
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertNotEqual(fixture.viewModel.selectedRestorationSettlement(), .pending, "attempt settled, not stranded")
            XCTAssertEqual(fixture.viewModel.test_ownerValidatedSidebarRestoreJoin?.selected.isSettled ?? true, true)
            XCTAssertEqual(session.items.map(\.id), [localItem.id], "local items are not overwritten")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript)
        }
    }
}

/// §4.3: ongoing local sends after a cancelled-drift settlement keep reaching the UI, not a one-off frame.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testSubsequentLocalMutationAfterCancelledDriftReachesTranscriptUI() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date()),
                for: workspace
            )
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            session.appendItem(AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Sent while restoring"))
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            let laterItem = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Sent afterwards")
            session.appendItem(laterItem)

            let presentedIDs = fixture.viewModel.ui.transcript.snapshot.presentation.workingRows.map(\.id)
            XCTAssertTrue(presentedIDs.contains(laterItem.id), "later local send is presented; got \(presentedIDs)")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript)
            XCTAssertFalse(session.hasLoadedPersistedState, "no completion latch")

            // A hidden cancelled load can update canonical state without rendering any rows.
            let vm = fixture.viewModel
            vm.test_setAllowsScheduledDerivedTranscriptRefreshWithoutPromptManager(true)
            let other = UUID()
            vm.test_setCurrentTabIDOverride(other)
            vm.test_publishLoadingTranscriptPresentation(tabID: other)
            let hidden = AgentChatItem.user("Written while hidden", sequenceIndex: session.nextSequenceIndex)
            session.appendItem(hidden)
            await vm.test_drainScheduledDerivedTranscriptRefresh(tabID: fixture.tabID)
            XCTAssertEqual(session.transcript.turns.last?.request?.id, hidden.id)
            XCTAssertFalse(session.workingTranscriptProjection.workingRows.contains { $0.id == hidden.id })

            vm.test_setCurrentTabIDOverride(fixture.tabID)
            vm.onTabChanged(fixture.tabID)
            let reopened = vm.ui.transcript.snapshot
            XCTAssertEqual(reopened.presentation.workingRows.last?.id, hidden.id)
            XCTAssertFalse(reopened.isHydrated)
            XCTAssertFalse(session.hasLoadedPersistedState)
            XCTAssertNil(session.persistedLoadTask)
            let entries = await fixture.gate.entries
            XCTAssertEqual(entries, 1)
        }
    }
}

/// §4.3: a cancellation thrown by preparation is not a failure and does not newly latch completion.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testCancellationThrownDuringPreparationIsInterruptedWithoutLatch() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)

            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.fail(CancellationError())
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertFalse(session.hasLoadedPersistedState, "cancellation must not newly latch completion")
            XCTAssertNil(session.qualifiedRestorationReadiness.terminalFailure, "no failure proof")
            guard case .unavailable(.interrupted, _) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("expected interrupted, got \(fixture.viewModel.ui.transcript.snapshot.panePresentation)")
            }
        }
    }
}

/// §4.2 provenance: a deliberately created fresh chat (bound, not yet durable) is welcome, never restoring.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testClearedFreshCarrierCannotPublishItsOldTranscript() async throws {
        try await withSavedSelectedTab(bound: false) { fixture in
            let session = fixture.viewModel.session(for: fixture.tabID)
            let allocated = try XCTUnwrap(fixture.viewModel.test_ensureSessionBoundToTab(session))
            fixture.viewModel.markSessionAsFreshlyCreated(session)
            XCTAssertTrue(fixture.viewModel.canPresentDerivedTranscript(for: session))
            XCTAssertTrue(fixture.manager.compareAndSetActiveAgentSessionID(expected: allocated, replacement: nil, forTabID: fixture.tabID))
            XCTAssertFalse(fixture.viewModel.canPresentDerivedTranscript(for: session))
        }
    }

    func testFreshlyCreatedBoundChatIsWelcome() async throws {
        try await withSavedSelectedTab(bound: false) { fixture in
            let session = fixture.viewModel.session(for: fixture.tabID)
            let allocated = try XCTUnwrap(fixture.viewModel.test_ensureSessionBoundToTab(session))
            XCTAssertEqual(session.persistentSessionBindingIdentity?.sessionID, allocated, "bound, not durable")
            XCTAssertTrue(session.qualifiedRestorationReadiness.isCreating, "fresh creation remains unsaved")

            fixture.viewModel.markSessionAsFreshlyCreated(session)

            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome)
        }
    }
}

/// §4.2 route activation: a routed rebind to another saved conversation settles its applied payload.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testRouteActivationOfSavedConversationPresentsAppliedTranscript() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            let routedSessionID = UUID()
            var routed = AgentSession(id: routedSessionID, name: "Routed", savedAt: Date())
            routed.items = [AgentChatItemPersist(
                from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Routed conversation")
            )]
            _ = try await AgentSessionDataService.shared.saveAgentSession(routed, for: workspace)

            let result = await fixture.viewModel.activateRoutedAgentSession(
                tabID: fixture.tabID,
                sessionID: routedSessionID,
                workspace: workspace
            )

            XCTAssertEqual(result, .ready)
            XCTAssertEqual(fixture.viewModel.sessions[fixture.tabID]?.activeAgentSessionID, routedSessionID)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript)
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.2/§4.4 row 7: an empty routed saved conversation is welcome once its payload applied.
    func testRouteActivationOfEmptySavedConversationIsWelcomeAfterApply() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            let routedSessionID = UUID()
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(id: routedSessionID, name: "Routed empty", savedAt: Date()),
                for: workspace
            )

            let result = await fixture.viewModel.activateRoutedAgentSession(
                tabID: fixture.tabID,
                sessionID: routedSessionID,
                workspace: workspace
            )

            XCTAssertEqual(result, .ready)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome)
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.2/§4.5: the real transition of a settled saved tab to unbound publishes settled-unbound welcome;
    /// the previous scope's missing outcome is not presented for the new unbound scope.
    func testRealUnbindTransitionPublishesSettledUnboundWelcome() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            guard case .unavailable(.missing, _) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("precondition: saved outcome missing")
            }

            _ = fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: nil,
                on: session,
                updateWorkspaceMetadata: true
            )

            XCTAssertNil(session.persistentSessionBindingIdentity, "session unbound")
            XCTAssertNil(fixture.manager.activeAgentSessionID(forTabID: fixture.tabID), "workspace tab unbound")
            XCTAssertTrue(fixture.viewModel.agentSessionLinkDiscoveryState.isComplete, "discovery settled")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome)
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.4 row 3: a current run with no rows yet is presented as running, not restoring/welcome.
    func testCurrentRunWithoutRowsDuringRestorationPresentsRunning() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .restoring)

            session.runState = .running

            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .runningOrWaiting)
            session.runState = .idle
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.2/§4.4 rows 4–5: for a genuinely unbound selected tab, unresolved discovery of the current
    /// workspace is restoring; settling that discovery publishes settled-unbound welcome.
    func testUnboundSelectedTabResolvesDiscoveryThenWelcome() async throws {
        try await withSavedSelectedTab(bound: false) { fixture in
            let workspaceID = try XCTUnwrap(fixture.manager.activeWorkspace?.id)
            XCTAssertNil(fixture.manager.activeAgentSessionID(forTabID: fixture.tabID), "no saved binding")
            // The live runtime session (if materialized) is the target and must itself be unbound.
            let runtime = fixture.viewModel.sessions[fixture.tabID]
            XCTAssertNil(runtime?.persistentSessionBindingIdentity, "live runtime session unbound")
            XCTAssertTrue(runtime.map { fixture.viewModel.activeSession === $0 } ?? true, "live dictionary identity")
            XCTAssertTrue(runtime?.items.isEmpty ?? true, "no usable content")
            XCTAssertFalse(runtime?.runState.isActive ?? false, "no current run")
            XCTAssertEqual(fixture.viewModel.currentPaneOwner?.workspaceID, workspaceID, "current owner/workspace")
            XCTAssertTrue(fixture.viewModel.agentSessionLinkDiscoveryState.isComplete, "switch epoch settled")

            let epoch = fixture.viewModel.beginAgentSessionLinkDiscoveryEpoch(workspaceID: workspaceID)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .resolving)

            fixture.viewModel.completeAgentSessionLinkDiscoveryEpoch(epoch)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome)
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.3/§4.4 row 11: a real switch to no workspace settles ordinary welcome; an earlier saved
    /// target's restoring/unavailable state never survives into the settled no-workspace pane.
    func testRealSwitchToNoWorkspaceSettlesWelcome() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            guard case .unavailable(.missing, _) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("precondition: saved outcome missing")
            }

            fixture.manager.activeWorkspace = nil
            fixture.viewModel.test_setCurrentTabIDOverride(nil)
            await fixture.viewModel.handleWorkspaceSwitch(nil)

            XCTAssertNil(fixture.manager.activeWorkspaceID, "no active workspace")
            XCTAssertTrue(fixture.viewModel.sessions.isEmpty, "no live sessions")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome)
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.3/§4.4 row 9: with session persistence suppressed, an expected saved target with no content is
    /// explicit unavailable with no Retry, never restoring or welcome.
    func testSuppressedPersistenceSavedTargetIsUnavailableWithoutRetry() async throws {
        try await withSavedSelectedTab(suppressPersistence: true) { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            let entries = await fixture.gate.entries
            XCTAssertEqual(entries, 0, "suppressed branch never prepares disk")
            XCTAssertEqual(
                fixture.viewModel.ui.transcript.snapshot.panePresentation,
                .unavailable(.persistenceSuppressed, retry: nil)
            )
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.3 control: with persistence suppressed, a deliberately created fresh chat stays usable.
    func testSuppressedPersistenceFreshChatStaysWelcome() async throws {
        try await withSavedSelectedTab(bound: false, suppressPersistence: true) { fixture in
            let session = fixture.viewModel.session(for: fixture.tabID)
            _ = try XCTUnwrap(fixture.viewModel.test_ensureSessionBoundToTab(session))
            XCTAssertTrue(session.qualifiedRestorationReadiness.isCreating, "fresh creation remains unsaved")
            fixture.viewModel.markSessionAsFreshlyCreated(session)

            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome)
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.4 row 1/§4.5: after a real canonical rebind to another saved session, the previous
    /// incarnation's rows are not shown while the new scope awaits its own attempt.
    func testRebindDoesNotPresentPreviousIncarnationRows() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            let oldItemID = UUID()
            saved.items = [AgentChatItemPersist(
                from: AgentChatItem(id: oldItemID, timestamp: Date(), kind: .user, text: "Previous incarnation")
            )]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript, "precondition")

            let newSessionID = UUID()
            let installed = try XCTUnwrap(fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: newSessionID,
                on: session,
                updateWorkspaceMetadata: true
            ))
            XCTAssertEqual(installed.sessionID, newSessionID, "canonical rebind installed")
            XCTAssertEqual(session.persistentSessionBindingIdentity?.sessionID, newSessionID, "runtime rebound")
            XCTAssertEqual(fixture.manager.activeAgentSessionID(forTabID: fixture.tabID), newSessionID, "selected metadata rebound")

            let presentedIDs = fixture.viewModel.ui.transcript.snapshot.presentation.workingRows.map(\.id)
            XCTAssertFalse(presentedIDs.contains(oldItemID), "previous incarnation rows not presented")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .resolving)
        }
    }
}

/// §4.6 explicit Retry on the same VM, observed at the UI store.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testRetryOfMissingSavedConversationAdmitsReplacementAttemptAndRestores() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let firstLoad = try XCTUnwrap(session.persistedLoadTask)
            await fixture.gate.open()
            await firstLoad.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            guard case let .unavailable(.missing, retry?) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("precondition: missing with Retry")
            }
            let bindingBefore = session.persistentSessionBindingIdentity
            let revisionBefore = session.sourceItemsRevision
            session.draftText = "Unsent draft"

            let result = fixture.viewModel.retryTranscriptRestoration(retry)

            XCTAssertEqual(result, .started)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .restoring)
            XCTAssertNotEqual(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.attemptID, retry.attemptID)
            XCTAssertTrue(fixture.viewModel.sessions[fixture.tabID] === session, "same session object")
            XCTAssertEqual(session.persistentSessionBindingIdentity, bindingBefore, "binding unchanged")
            XCTAssertEqual(session.sourceItemsRevision, revisionBefore, "source items unchanged")
            XCTAssertEqual(session.draftText, "Unsent draft", "draft unchanged")
            // The admitted replacement reaches the real preparation boundary once; await its loader.
            await fixture.gate.waitUntilEntered(count: 2)
            await session.persistedLoadTask?.value
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    private func settleMissing(_ fixture: Fixture) async throws -> (AgentModeViewModel.TabSession, AgentTranscriptRetryTarget) {
        fixture.viewModel.setAgentModeActive(true)
        let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
        await fixture.gate.waitUntilEntered()
        let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
        let firstLoad = try XCTUnwrap(session.persistedLoadTask)
        await fixture.gate.open()
        await firstLoad.value
        await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
        var missingRetry: AgentTranscriptRetryTarget?
        if case let .unavailable(.missing, retry) = fixture.viewModel.ui.transcript.snapshot.panePresentation {
            missingRetry = retry
        }
        let retry = try XCTUnwrap(missingRetry, "precondition: saved outcome missing with a Retry target")
        return (session, retry)
    }

    /// §4.6 controls: repeated clicks join the admitted replacement; an obsolete target is stale.
    func testRetryDeduplicatesRepeatedClicksAndRejectsObsoleteTarget() async throws {
        try await withSavedSelectedTab { fixture in
            let (session, retry) = try await settleMissing(fixture)

            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .started)
            let admitted = fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.attemptID
            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .alreadyLoading)
            XCTAssertEqual(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.attemptID, admitted, "one admission")
            await fixture.gate.waitUntilEntered(count: 2)
            await session.persistedLoadTask?.value

            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .stale, "obsolete attempt target")
        }
    }

    /// §4.6 control: newer local content makes Retry unsafe; it is rejected and local items survive.
    func testRetryRejectsNewerLocalContent() async throws {
        try await withSavedSelectedTab { fixture in
            let (session, retry) = try await settleMissing(fixture)
            let localItem = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Local after missing")
            session.appendItem(localItem)

            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .notRetryable)
            XCTAssertEqual(session.items.map(\.id), [localItem.id])
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.6: safety is revalidated before deduplication; a newer local revision rejects a re-click even
    /// while the admitted replacement is loading.
    func testRetryReclickAfterNewerLocalRevisionIsNotRetryableWhileLoading() async throws {
        try await withSavedSelectedTab { fixture in
            let (session, retry) = try await settleMissing(fixture)
            await fixture.gate.rearm()
            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .started)
            await fixture.gate.waitUntilEntered(count: 2)

            session.appendItem(AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Local during retry"))

            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .notRetryable)
            await fixture.gate.open()
            await session.persistedLoadTask?.value
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.6: deduplication joins only the request the replacement was admitted for; a foreign
    /// attempt identity is stale.
    func testRetryWithForeignAttemptIdentityWhileLoadingIsStale() async throws {
        try await withSavedSelectedTab { fixture in
            let (session, retry) = try await settleMissing(fixture)
            await fixture.gate.rearm()
            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .started)
            await fixture.gate.waitUntilEntered(count: 2)
            let foreign = AgentTranscriptRetryTarget(
                target: retry.target,
                attemptID: UUID(),
                sourceItemsRevision: retry.sourceItemsRevision
            )

            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(foreign), .stale)
            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .alreadyLoading, "original request joins")
            await fixture.gate.open()
            await session.persistedLoadTask?.value
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.6: Retry revalidates the full captured target (owner kind included), not the scope alone.
    func testRetryWithMismatchedOwnerKindIsStale() async throws {
        try await withSavedSelectedTab { fixture in
            let (_, retry) = try await settleMissing(fixture)
            let wrongOwner = AgentTranscriptRetryTarget(
                target: AgentTranscriptPaneTarget(
                    owner: .noWorkspace,
                    tabID: retry.target.tabID,
                    sessionActivationGeneration: retry.target.sessionActivationGeneration,
                    scope: retry.target.scope
                ),
                attemptID: retry.attemptID,
                sourceItemsRevision: retry.sourceItemsRevision
            )

            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(wrongOwner), .stale)
            XCTAssertEqual(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.attemptID, retry.attemptID, "nothing admitted")
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.6: the existing loader adopts the SAME admitted replacement (no second mint), and the prior
    /// terminal proof stays fail-closed until a real outcome.
    func testRetryLoaderAdoptsAdmittedReplacementWithoutSecondMintOrProofChange() async throws {
        try await withSavedSelectedTab { fixture in
            let (session, retry) = try await settleMissing(fixture)
            await fixture.gate.rearm()
            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .started)
            let replacementID = try XCTUnwrap(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.attemptID)

            await fixture.gate.waitUntilEntered(count: 2)
            let producer = try XCTUnwrap(session.persistedLoadTask, "actual prepared producer")
            XCTAssertEqual(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.attemptID, replacementID)
            XCTAssertEqual(session.qualifiedRestorationReadiness.terminalFailure, .missingPayload, "proof unchanged")
            await fixture.gate.open()
            await producer.value

            let settled = fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.phase
            guard case let .settled(attempt, .missingPayload) = settled else {
                return XCTFail("expected settled missing, got \(String(describing: settled))")
            }
            XCTAssertEqual(attempt.attemptID, replacementID, "same admitted replacement settled")
            let entries = await fixture.gate.entries
            XCTAssertEqual(entries, 2, "no second mint/preparation")
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.5: the published snapshot carries the actual current pane target it was classified against.
    func testSnapshotCarriesCurrentPaneTargetDuringRestoration() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let expectedScope = try XCTUnwrap(fixture.viewModel.transcriptPresentationScope(for: session))

            let target = fixture.viewModel.ui.transcript.snapshot.paneTarget
            XCTAssertEqual(target.tabID, fixture.tabID)
            XCTAssertEqual(target.scope, expectedScope)
            XCTAssertEqual(target.sessionActivationGeneration, fixture.viewModel.test_sessionActivationGeneration)
            XCTAssertEqual(target.owner, try .owner(XCTUnwrap(fixture.viewModel.currentPaneOwner)))
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.2: allocating the first persistent binding for a fresh unbound chat preserves fresh origin.
    func testFirstBindingOfFreshUnboundChatStaysWelcome() async throws {
        try await withSavedSelectedTab(bound: false) { fixture in
            let session = fixture.viewModel.session(for: fixture.tabID)
            XCTAssertNil(session.persistentSessionBindingIdentity, "precondition: unbound")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome, "precondition")

            let allocated = try XCTUnwrap(fixture.viewModel.test_ensureSessionBoundToTab(session))

            XCTAssertEqual(session.persistentSessionBindingIdentity?.sessionID, allocated, "first binding allocated")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome)
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.2 atomicity control: first-binding allocation publishes no transient restoring frame.
    func testFirstBindingAllocationPublishesNoTransientRestoringFrame() async throws {
        try await withSavedSelectedTab(bound: false) { fixture in
            let session = fixture.viewModel.session(for: fixture.tabID)
            var published: [AgentTranscriptUISnapshot] = []
            let subscription = fixture.viewModel.ui.transcript.observeSnapshotsForTesting(emitCurrent: false) {
                published.append($0)
            }

            let allocated = try XCTUnwrap(fixture.viewModel.test_ensureSessionBoundToTab(session))
            subscription.cancel()

            let last = try XCTUnwrap(published.last, "at least one publication")
            XCTAssertFalse(published.map(\.panePresentation).contains(.restoring), "published: \(published.map(\.panePresentation))")
            XCTAssertEqual(last.panePresentation, .welcome)
            XCTAssertEqual(last.paneTarget.scope?.binding?.sessionID, allocated, "final target is the allocated scope")
            XCTAssertEqual(last.paneTarget.scope, fixture.viewModel.transcriptPresentationScope(for: session), "current scope")
        }
    }
}

/// §4.5 D1 on real observers: a workspace open's forced activation followed by the prompt manager's own
/// selection publication must preserve the restoration continuation's generation and let it settle.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testWorkspaceOpenSelectionPublicationPreservesRestorationContinuation() async throws {
        let sandbox = try WorkspaceTestProcessSandbox.validate()
        let root = sandbox.appendingPathComponent("restoration-d1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dataService = AgentSessionDataService.shared
        await dataService.test_setWorkspaceRootOverride(root)
        let gate = PrepareGate()
        let tabID = UUID()
        let sessionID = UUID()
        await dataService.test_setAfterHydrationPrepareHook { preparedSessionID in
            guard preparedSessionID == sessionID else { return }
            try await gate.hold()
        }
        // windowID -1 matches the helper's PromptViewModel so the real observer's window guard applies.
        let viewModel = AgentModeViewModel(
            testWindowID: -1,
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(
            on: viewModel,
            tabID: UUID(),
            name: "Origin"
        )
        let prompt = manager.promptViewModel
        viewModel.test_setCurrentTabIDOverride(nil)
        viewModel.promptManager = prompt
        viewModel.test_setupObservers()
        let completions = ActivationCompletions()
        viewModel.test_afterTabActivationContinuation = { tabID, generation in
            completions.record(tabID: tabID, generation: generation)
        }
        let target = WorkspaceModel(
            name: "Restored",
            repoPaths: [],
            ephemeralFlag: true,
            composeTabs: [ComposeTabState(id: tabID, name: "Saved", activeAgentSessionID: sessionID)],
            activeComposeTabID: tabID
        )
        manager.workspaces.append(target)
        var firstError: Error?
        do {
            viewModel.setAgentModeActive(true)
            let generationBeforeOpen = viewModel.test_sessionActivationGeneration
            _ = await manager.switchWorkspace(to: target, saveState: false, reason: "restorationD1")
            await gate.waitUntilEntered()
            let session = try XCTUnwrap(viewModel.sessions[tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            XCTAssertEqual(prompt.activeComposeTabID, tabID, "precondition: prompt manager published the selection")
            XCTAssertEqual(viewModel.currentTabID, tabID, "precondition: real current tab, no override")

            await gate.open()
            await loadTask.value
            let completedGeneration = await completions.waitForFirst(tabID: tabID)
            let generationAfter = viewModel.test_sessionActivationGeneration

            XCTAssertEqual(
                completedGeneration,
                generationAfter,
                "restoration continuation's generation preserved (before open \(generationBeforeOpen))"
            )
            XCTAssertNil(viewModel.ui.transcript.snapshot.activeSessionLoadInProgressTabID, "load-in-progress settled")
        } catch {
            firstError = error
        }
        let pendingLoads = viewModel.sessions.values.compactMap(\.persistedLoadTask)
        pendingLoads.forEach { $0.cancel() }
        await gate.open()
        for task in pendingLoads {
            await task.value
        }
        await viewModel.test_waitForSessionListCacheRefresh()
        do {
            try await viewModel.test_drainWorkspaceSwitchBackgroundCleanup()
        } catch {
            firstError = firstError ?? error
        }
        await viewModel.test_retireAndCancelFixture()
        viewModel.test_afterTabActivationContinuation = nil
        await dataService.test_setAfterHydrationPrepareHook(nil)
        await dataService.test_setWorkspaceRootOverride(nil)
        do {
            try FileManager.default.removeItem(at: root)
        } catch {
            firstError = firstError ?? error
        }
        withExtendedLifetime((manager, prompt)) {}
        if let firstError {
            throw firstError
        }
    }
}

/// §4.5 D1 regression on real observers: a forced workspace activation followed by the prompt manager's
/// real selection publication of the same tab must not advance the activation generation or strand the
/// restoration continuation.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testForcedActivationThenRealSelectionPublicationPreservesContinuation() async throws {
        let sandbox = try WorkspaceTestProcessSandbox.validate()
        let root = sandbox.appendingPathComponent("restoration-d1-forced-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dataService = AgentSessionDataService.shared
        await dataService.test_setWorkspaceRootOverride(root)
        let gate = PrepareGate()
        let tabID = UUID()
        let sessionID = UUID()
        await dataService.test_setAfterHydrationPrepareHook { preparedSessionID in
            guard preparedSessionID == sessionID else { return }
            try await gate.hold()
        }
        let viewModel = AgentModeViewModel(
            testWindowID: -1,
            testWorkspacePath: root.path,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let manager = AgentSessionLinkEndpointTestSupport.installWorkspace(on: viewModel, tabID: tabID, name: "Restored")
        let prompt = manager.promptViewModel
        var workspace = manager.workspaces[0]
        workspace.composeTabs = [ComposeTabState(id: tabID, name: "Saved", activeAgentSessionID: sessionID)]
        workspace.activeComposeTabID = tabID
        manager.workspaces = [workspace]
        manager.activeWorkspace = workspace
        viewModel.test_setCurrentTabIDOverride(nil)
        viewModel.promptManager = prompt
        viewModel.test_setupObservers()
        let completions = ActivationCompletions()
        viewModel.test_afterTabActivationContinuation = { tabID, generation in
            completions.record(tabID: tabID, generation: generation)
        }
        var publications: [(windowID: Int?, tabID: UUID?)] = []
        let publicationObserver = NotificationCenter.default.publisher(for: .activeComposeTabChanged)
            .sink { publications.append(($0.userInfo?["windowID"] as? Int, $0.userInfo?["tabID"] as? UUID)) }
        var firstError: Error?
        do {
            viewModel.setAgentModeActive(true)
            XCTAssertNil(prompt.activeComposeTabID, "precondition: prompt selection not yet published")
            await viewModel.handleWorkspaceSwitch(workspace)
            await gate.waitUntilEntered()
            let session = try XCTUnwrap(viewModel.sessions[tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            let generationAfterForcedEntry = viewModel.test_sessionActivationGeneration

            await prompt.switchComposeTab(tabID)
            XCTAssertTrue(
                publications.contains { $0.windowID == -1 && $0.tabID == tabID },
                "precondition: real selection publication observed; got \(publications)"
            )
            XCTAssertEqual(prompt.activeComposeTabID, tabID, "precondition: prompt selection")
            XCTAssertEqual(viewModel.currentTabID, tabID, "precondition: real current tab")

            await gate.open()
            await loadTask.value
            let completedGeneration = await completions.waitForFirst(tabID: tabID)

            XCTAssertEqual(
                viewModel.test_sessionActivationGeneration,
                generationAfterForcedEntry,
                "duplicate selection must not advance the activation generation"
            )
            XCTAssertEqual(completedGeneration, viewModel.test_sessionActivationGeneration, "continuation ran current")
            XCTAssertNil(viewModel.ui.transcript.snapshot.activeSessionLoadInProgressTabID, "load-in-progress settled")
        } catch {
            firstError = error
        }
        publicationObserver.cancel()
        let pendingLoads = viewModel.sessions.values.compactMap(\.persistedLoadTask)
        pendingLoads.forEach { $0.cancel() }
        await gate.open()
        for task in pendingLoads {
            await task.value
        }
        await viewModel.test_waitForSessionListCacheRefresh()
        do {
            try await viewModel.test_drainWorkspaceSwitchBackgroundCleanup()
        } catch {
            firstError = firstError ?? error
        }
        await viewModel.test_retireAndCancelFixture()
        viewModel.test_afterTabActivationContinuation = nil
        await dataService.test_setAfterHydrationPrepareHook(nil)
        await dataService.test_setWorkspaceRootOverride(nil)
        do {
            try FileManager.default.removeItem(at: root)
        } catch {
            firstError = firstError ?? error
        }
        withExtendedLifetime((manager, prompt)) {}
        if let firstError {
            throw firstError
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.5 forced re-entry (setAgentModeActive reset): re-presenting the same complete target that already
    /// has live restoration work joins it; the existing continuation is not abandoned.
    func testAgentModeReactivationJoinsLiveRestorationOfSameTarget() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            let generationWithLiveWork = fixture.viewModel.test_sessionActivationGeneration

            fixture.viewModel.setAgentModeActive(true)

            XCTAssertEqual(
                fixture.viewModel.test_sessionActivationGeneration,
                generationWithLiveWork,
                "same complete target with live work joins; generation preserved"
            )
            await fixture.gate.open()
            await loadTask.value
            let completedGeneration = await fixture.completions.waitForFirst(tabID: fixture.tabID)
            XCTAssertEqual(completedGeneration, fixture.viewModel.test_sessionActivationGeneration, "original continuation current")
            XCTAssertNil(fixture.viewModel.ui.transcript.snapshot.activeSessionLoadInProgressTabID)
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.5 forced re-entry (index batch resume): an index batch for the selected tab while its restoration
    /// is live joins that work; repeated batches never abandon the settling continuation.
    /// §4.5 join window: an index batch queued ahead of the activation continuation's first turn resumes
    /// before that continuation has installed its load. It must join the current activation, never mint a
    /// successor generation that abandons it (the intermittent ordering behind the test below).
    func testIndexResumeBeforeContinuationFirstTurnJoinsCurrentActivation() async throws {
        try await withSavedSelectedTab { fixture in
            let viewModel = fixture.viewModel
            viewModel.setAgentModeActive(true)
            let activationGeneration = viewModel.test_sessionActivationGeneration
            let session = try XCTUnwrap(viewModel.sessions[fixture.tabID])
            XCTAssertNil(session.persistedLoadTask, "precondition: continuation has not taken its first turn")

            XCTAssertTrue(viewModel.test_resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: [fixture.tabID]))
            XCTAssertEqual(viewModel.test_sessionActivationGeneration, activationGeneration, "resume joined")

            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            let completedGeneration = await fixture.completions.waitForFirst(tabID: fixture.tabID)
            XCTAssertEqual(completedGeneration, activationGeneration, "the joined continuation completed")
            let entries = await fixture.gate.entries
            XCTAssertEqual(entries, 1, "one load for the joined activation")
        }
    }

    func testIndexBatchResumeJoinsLiveRestorationOfSameTarget() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            saved.composeTabID = fixture.tabID
            saved.workspaceID = workspace.id
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            let generationWithLiveWork = fixture.viewModel.test_sessionActivationGeneration

            await fixture.viewModel.test_waitForSessionListCacheRefresh()

            XCTAssertNotNil(fixture.viewModel.test_ownerValidatedSessionIndex[fixture.sessionID], "precondition: index batch applied")
            XCTAssertEqual(fixture.viewModel.test_sessionActivationGeneration, generationWithLiveWork, "resume joined")
            // Capture the current generation synchronously at the original continuation's actual completion,
            // forwarding to the fixture's recorder unchanged.
            var currentGenerationAtCompletion: Int?
            let forward = fixture.viewModel.test_afterTabActivationContinuation
            fixture.viewModel.test_afterTabActivationContinuation = { tabID, generation in
                if tabID == fixture.tabID, currentGenerationAtCompletion == nil {
                    currentGenerationAtCompletion = fixture.viewModel.test_sessionActivationGeneration
                }
                forward?(tabID, generation)
            }
            await fixture.gate.open()
            await loadTask.value
            let completedGeneration = await fixture.completions.waitForFirst(tabID: fixture.tabID)
            XCTAssertEqual(completedGeneration, generationWithLiveWork, "restoration continuation ran joined")
            XCTAssertEqual(
                currentGenerationAtCompletion,
                generationWithLiveWork,
                "joined continuation was still current when it completed"
            )
            XCTAssertNil(fixture.viewModel.ui.transcript.snapshot.activeSessionLoadInProgressTabID)
        }
    }
}

/// Real-observer fixture: headless VM with the real prompt manager attached and the real production
/// observers installed (`test_setupObservers`), windowID -1 matching the helper's prompt manager, no
/// current-tab override. Sandbox first; bounded teardown before shared state resets.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testRealObserverFixtureJoinsWorkspaceFlushBeforeRemovingStorage() async throws {
        enum BodyFailure: Error {
            case expected
        }

        let sandbox = try WorkspaceTestProcessSandbox.validate()
        for bodyFails in [false, true] {
            let writeEntered = expectation(description: "workspace listener entered session writer")
            writeEntered.assertForOverFulfill = false
            let drainEntered = expectation(description: "fixture joined outstanding session persistence")
            let writeGate = PrepareGate()
            var fixtureRoot: URL?
            var retainedSession: AgentTabSession?
            var wroteBeforeRemoval = false
            var observedDrain = false
            let fixtureTask = Task { @MainActor in
                // Exercise teardown directly: the throwing case intentionally retains an error,
                // so it must not invoke the wrapper's failure-only XCTFail diagnostic.
                try await performWithRealObserverSavedTab(
                    sandbox: sandbox, bound: true, trace: RestorationFixtureFailureTrace()
                ) { fixture in
                    let root = try URL(fileURLWithPath: XCTUnwrap(fixture.viewModel.workspacePathProvider()))
                    fixtureRoot = root
                    var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
                    saved.items = [AgentChatItemPersist(
                        from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Retained transcript")
                    )]
                    _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: fixture.workspace)
                    fixture.viewModel.setAgentModeActive(true)
                    await fixture.viewModel.handleWorkspaceSwitch(fixture.workspace)
                    try await AsyncTestWait.waitUntil("restoration fixture hydration prepared", timeout: 15) {
                        await fixture.gate.entries >= 1
                    }
                    let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
                    let load = try XCTUnwrap(session.persistedLoadTask)
                    await fixture.gate.open()
                    await load.value
                    await fixture.prompt.switchComposeTab(fixture.tabID)
                    retainedSession = session
                    fixture.viewModel.test_setSuppressesAgentSessionPersistence(false)
                    fixture.viewModel.test_setAgentSessionSaver { [weak viewModel = fixture.viewModel] _, _, _ in
                        writeEntered.fulfill()
                        try await writeGate.hold()
                        let marker = root.appendingPathComponent("joined-session-write")
                        try Data("settled".utf8).write(to: marker)
                        wroteBeforeRemoval = true
                        viewModel?.persistenceRuntime.scheduleSave(for: session.tabID)
                        return marker
                    }
                    fixture.viewModel.test_beforeSessionPersistenceDrainWait = {
                        if !observedDrain {
                            observedDrain = true
                            drainEntered.fulfill()
                        }
                    }
                    session.isDirty = true
                    fixture.manager.pollAndSaveState()
                    await fulfillment(of: [writeEntered], timeout: 15)
                    if bodyFails { throw BodyFailure.expected }
                }
            }

            let drainResult = await XCTWaiter.fulfillment(of: [drainEntered], timeout: 15)
            await writeGate.open()
            let result = await fixtureTask.result
            XCTAssertEqual(drainResult, .completed)
            switch result {
            case .success:
                XCTAssertFalse(bodyFails)
            case let .failure(error):
                XCTAssertTrue(bodyFails && error is BodyFailure, "Preserve the original fixture error: \(error)")
            }
            XCTAssertTrue(wroteBeforeRemoval, "Fixture storage must outlive the real before-save listener's writer")
            XCTAssertNil(retainedSession?.saveDebounceTask, "A successor scheduled during the joined flush must also drain")
            XCTAssertFalse(try FileManager.default.fileExists(atPath: XCTUnwrap(fixtureRoot).path))
        }
    }

    func testFixtureFailureTraceRecordsCancellationAndFiltersFrameworkErrors() async {
        let trace = RestorationFixtureFailureTrace()
        trace.invocationID = "restoration-observer-test"
        let cancellationTrace = trace.cancellationTrace
        let task = Task { @MainActor in
            await withTaskCancellationHandler {
                trace.phase = "body"
                return trace.failureMessage(for: CancellationError())
            } onCancel: {
                cancellationTrace.recordCancellation()
            }
        }
        task.cancel()
        let message = await task.value
        XCTAssertTrue(message.contains("invocation=restoration-observer-test"))
        XCTAssertTrue(message.contains("phaseElapsed: setup="))
        XCTAssertTrue(message.contains(", body="))
        XCTAssertTrue(message.contains("firstObservedCancelledPhase=body"))
        XCTAssertEqual(cancellationTrace.cancellation?.phase, "setup")
        XCTAssertFalse(cancellationTrace.cancellation?.stack.isEmpty ?? true)
        XCTAssertFalse(RestorationFixtureFailureTrace.shouldDiagnose(XCTSkip("skip")))
        XCTAssertFalse(RestorationFixtureFailureTrace.shouldDiagnose(NSError(domain: XCTestErrorDomain, code: 0)))
        XCTAssertTrue(RestorationFixtureFailureTrace.shouldDiagnose(CancellationError()))
        XCTAssertTrue(RestorationFixtureFailureTrace.shouldDiagnose(NSError(domain: NSCocoaErrorDomain, code: 513)))
    }

    /// §4.5: the same complete IDs with no live attempt or continuation start a real activation that
    /// reapplies current bindings; the selection publication is never ignored by tab ID alone.
    func testSameTabSelectionWithoutLiveWorkReappliesCurrentBindings() async throws {
        try await withRealObserverSavedTab { fixture in
            fixture.viewModel.test_setSidebarIndexBuilders(
                prioritized: { _ in AgentSessionSidebarBuildResult(entriesBySessionID: [:], preferredSessionIDByTabID: [:]) },
                stream: { _, _ in AsyncThrowingStream { $0.finish() } }
            )
            let savedItem = AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Saved content")
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            saved.items = [AgentChatItemPersist(from: savedItem)]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: fixture.workspace)
            fixture.viewModel.setAgentModeActive(true)
            XCTAssertNil(fixture.prompt.activeComposeTabID, "precondition: selection not yet published")
            await fixture.viewModel.handleWorkspaceSwitch(fixture.workspace)
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            let binding = session.persistentSessionBindingIdentity
            // An incidental index resume must not rescue the selection under test.
            await fixture.viewModel.test_waitForSessionListCacheRefresh()
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertTrue(session.hasLoadedPersistedState, "precondition: payload applied, no live work")
            XCTAssertNil(session.persistedLoadTask)
            XCTAssertNil(fixture.prompt.activeComposeTabID)
            XCTAssertEqual(session.items.map(\.id), [savedItem.id])
            XCTAssertTrue(fixture.viewModel.activeTranscriptPresentation.workingRows.isEmpty, "precondition: selection has not published rows")
            let generationBeforePublication = fixture.viewModel.test_sessionActivationGeneration

            await fixture.prompt.switchComposeTab(fixture.tabID)

            XCTAssertEqual(fixture.viewModel.currentTabID, fixture.tabID, "precondition: real publication")
            XCTAssertGreaterThan(fixture.viewModel.test_sessionActivationGeneration, generationBeforePublication)
            XCTAssertTrue(fixture.viewModel.sessions[fixture.tabID] === session)
            XCTAssertEqual(session.persistentSessionBindingIdentity, binding)
            XCTAssertEqual(fixture.viewModel.activeTranscriptPresentation.workingRows.map(\.id), [savedItem.id])
            XCTAssertEqual(fixture.viewModel.activeTranscriptPresentation.visibleRows.map(\.id), [savedItem.id])
            let snapshot = fixture.viewModel.ui.transcript.snapshot
            XCTAssertEqual(snapshot.panePresentation, .transcript)
            XCTAssertEqual(snapshot.presentation.workingRows.map(\.id), [savedItem.id])
            XCTAssertEqual(snapshot.presentation.visibleRows.map(\.text), [savedItem.text])
            XCTAssertNil(snapshot.activeSessionLoadInProgressTabID)
            let loadAttempts = await fixture.gate.entries
            XCTAssertEqual(loadAttempts, 1, "completed hydration is reused")
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.3/§4.5: a forced re-entry still activates, but never implicitly reloads a fully current saved
    /// cancelled (no-content) outcome; it stays interrupted with an explicit Retry.
    func testForcedReactivationDoesNotAutoRetryCurrentCancelledOutcome() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let firstGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: firstGeneration)
            XCTAssertFalse(session.hasLoadedPersistedState, "precondition: cancellation did not latch")
            guard case .unavailable(.interrupted, _) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("precondition: interrupted")
            }
            await fixture.gate.rearm()
            await fixture.gate.holdOnlyFirst()

            fixture.viewModel.setAgentModeActive(false)
            fixture.viewModel.setAgentModeActive(true)
            let reactivationGeneration = fixture.viewModel.test_sessionActivationGeneration
            XCTAssertGreaterThan(reactivationGeneration, firstGeneration, "real activation")
            await fixture.completions.wait(tabID: fixture.tabID, generation: reactivationGeneration)

            let entries = await fixture.gate.entries
            XCTAssertEqual(entries, 1, "no implicit disk reload")
            guard case .unavailable(.interrupted, _?) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("expected interrupted with Retry, got \(fixture.viewModel.ui.transcript.snapshot.panePresentation)")
            }
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.3 control: an obsolete cancelled scope never blocks a genuinely changed incarnation's load.
    func testCancelledOutcomeDoesNotBlockLoadOfChangedIncarnation() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let firstGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: firstGeneration)

            let reboundSessionID = UUID()
            let installed = try XCTUnwrap(fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: reboundSessionID,
                on: session,
                updateWorkspaceMetadata: true
            ))
            XCTAssertEqual(installed.sessionID, reboundSessionID, "precondition: changed incarnation")
            _ = await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID)

            let entries = await fixture.gate.entries
            XCTAssertEqual(entries, 1, "only the cancelled attempt reached the gate")
            XCTAssertNotEqual(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.scope.binding?.sessionID, fixture.sessionID)
            XCTAssertEqual(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.scope.binding?.sessionID, reboundSessionID, "changed incarnation admitted its own load")
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.6 control: explicit Retry of a current cancelled (no-content) target still admits its replacement
    /// through the real loader, which settles that same attempt with its real outcome.
    func testExplicitRetryOfCancelledOutcomeAdmitsReplacementThroughLoader() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let firstGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: firstGeneration)
            var interruptedRetry: AgentTranscriptRetryTarget?
            if case let .unavailable(.interrupted, retry) = fixture.viewModel.ui.transcript.snapshot.panePresentation {
                interruptedRetry = retry
            }
            let retry = try XCTUnwrap(interruptedRetry, "precondition: interrupted with Retry")
            XCTAssertNil(session.qualifiedRestorationReadiness.terminalFailure, "precondition: no proof from cancellation")

            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .started)
            let replacementID = try XCTUnwrap(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt?.attemptID)
            XCTAssertNotEqual(replacementID, retry.attemptID)
            await fixture.gate.waitUntilEntered(count: 2)
            await session.persistedLoadTask?.value

            let settled = fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.phase
            guard case let .settled(attempt, .missingPayload) = settled else {
                return XCTFail("expected settled missing, got \(String(describing: settled))")
            }
            XCTAssertEqual(attempt.attemptID, replacementID, "same admitted replacement settled")
            XCTAssertEqual(session.qualifiedRestorationReadiness.terminalFailure, .missingPayload, "real outcome proof only")
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.5 early invalidation: at the switch's active-ID publication the pane already targets the incoming
    /// workspace as awaiting its owner (restoring), without minting an owner or starting a load.
    func testActiveWorkspaceIDPublicationInvalidatesOutgoingPaneBeforeOwnerInstall() async throws {
        try await withRealObserverSavedTab { fixture in
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            saved.items = [AgentChatItemPersist(
                from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Outgoing content")
            )]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: fixture.workspace)
            fixture.viewModel.setAgentModeActive(true)
            await fixture.viewModel.handleWorkspaceSwitch(fixture.workspace)
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.prompt.switchComposeTab(fixture.tabID)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript, "precondition: outgoing")

            let incomingTabID = UUID()
            let incoming = WorkspaceModel(
                name: "Incoming",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: incomingTabID, name: "Incoming", activeAgentSessionID: UUID())],
                activeComposeTabID: incomingTabID
            )
            fixture.manager.workspaces.append(incoming)
            let switchGate = PrepareGate()
            fixture.manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { workspaceID in
                guard workspaceID == incoming.id else { return }
                try? await switchGate.hold()
            }
            let switchTask = Task { await fixture.manager.switchWorkspace(to: incoming, saveState: false, reason: "earlyOwner") }
            await switchGate.waitUntilEntered()

            XCTAssertEqual(fixture.manager.activeWorkspaceID, incoming.id, "precondition: active ID published")
            XCTAssertNotEqual(fixture.viewModel.sessionIndexOwner?.workspaceID, incoming.id, "no owner installed yet")
            XCTAssertNil(fixture.viewModel.sessions[incomingTabID], "observer created no session/load")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.paneTarget.owner, .awaitingOwner(workspaceID: incoming.id))
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .resolving)

            await switchGate.open()
            _ = await switchTask.value
            fixture.manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §3/§4.5: an authority-only active-ID change (no switch, no queued adoption) settles; a selected
    /// saved binding with no owning runtime is unavailable, never an indefinite restoring spinner.
    func testAuthorityOnlyActiveIDChangeSettlesSavedSelectionUnowned() async throws {
        try await withRealObserverSavedTab { fixture in
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            saved.items = [AgentChatItemPersist(
                from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Outgoing content")
            )]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: fixture.workspace)
            fixture.viewModel.setAgentModeActive(true)
            await fixture.viewModel.handleWorkspaceSwitch(fixture.workspace)
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.prompt.switchComposeTab(fixture.tabID)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript, "precondition: outgoing")

            let unownedTabID = UUID()
            let unowned = WorkspaceModel(
                name: "Unowned",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: unownedTabID, name: "Saved elsewhere", activeAgentSessionID: UUID())],
                activeComposeTabID: unownedTabID
            )
            fixture.manager.workspaces.append(unowned)

            fixture.manager.activeWorkspace = unowned

            XCTAssertEqual(fixture.manager.activeWorkspaceID, unowned.id, "precondition: authority-only ID change")
            XCTAssertFalse(fixture.manager.isSwitchingWorkspace, "precondition: no switch")
            XCTAssertNotEqual(fixture.viewModel.sessionIndexOwner?.workspaceID, unowned.id, "no owner minted")
            XCTAssertNil(fixture.viewModel.sessions[unownedTabID], "no session/load created")
            XCTAssertEqual(
                fixture.viewModel.ui.transcript.snapshot.paneTarget.owner,
                .settledUnowned(workspaceID: unowned.id, hasSelectedSavedBinding: true)
            )
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .unavailable(.workspaceUnavailable, retry: nil))
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §3/§4.5 queued adoption: between the real listener queuing owner adoption and its installation,
    /// the incoming workspace has a pending adoption (pane awaiting); after installation it is current.
    func testRealSwitchQueuedOwnerAdoptionIsPendingUntilInstalled() async throws {
        try await withRealObserverSavedTab { fixture in
            // The queued window does not need the outgoing hydration held; let it settle unhindered.
            await fixture.gate.open()
            fixture.viewModel.setAgentModeActive(true)
            await fixture.viewModel.handleWorkspaceSwitch(fixture.workspace)
            if let outgoingLoad = fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask {
                await outgoingLoad.value
            }
            let incomingTabID = UUID()
            let incoming = WorkspaceModel(
                name: "Incoming",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: incomingTabID, name: "Incoming")],
                activeComposeTabID: incomingTabID
            )
            fixture.manager.workspaces.append(incoming)
            var queuedOwner: AgentWorkspaceSessionIndexStore.SessionIndexOwner?
            var pendingWhenQueued = false
            var targetOwnerWhenQueued: AgentTranscriptPaneTarget.Owner?
            fixture.viewModel.test_afterWorkspaceSwitchAdoptionQueued = { owner in
                queuedOwner = owner
                pendingWhenQueued = fixture.viewModel.hasPendingOwnerAdoption(forWorkspaceID: incoming.id)
                targetOwnerWhenQueued = fixture.viewModel.ui.transcript.snapshot.paneTarget.owner
            }

            _ = await fixture.manager.switchWorkspace(to: incoming, saveState: false, reason: "queuedAdoption")
            fixture.viewModel.test_afterWorkspaceSwitchAdoptionQueued = nil
            await fixture.viewModel.test_waitForSessionListCacheRefresh()

            let owner = try XCTUnwrap(queuedOwner, "precondition: real listener queued adoption")
            XCTAssertEqual(owner.workspaceID, incoming.id)
            XCTAssertTrue(pendingWhenQueued, "pending adoption observed in the queued window")
            XCTAssertEqual(targetOwnerWhenQueued, .awaitingOwner(workspaceID: incoming.id))
            XCTAssertEqual(fixture.viewModel.currentPaneOwner, owner, "installed after the queued task ran")
            XCTAssertFalse(fixture.viewModel.hasPendingOwnerAdoption(forWorkspaceID: incoming.id), "no longer pending")
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// Latch for the actual queued adoption task's completion (passive DEBUG callback).
    private final class AdoptionCompletion {
        private var completed: Set<String> = []
        private var waiters: [String: CheckedContinuation<Void, Never>] = [:]

        func record(_ owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner) {
            let key = "\(String(describing: owner.workspaceID))#\(owner.activationEpoch)"
            completed.insert(key)
            waiters.removeValue(forKey: key)?.resume()
        }

        func wait(for owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner) async {
            let key = "\(String(describing: owner.workspaceID))#\(owner.activationEpoch)"
            guard !completed.contains(key) else { return }
            await withCheckedContinuation { waiters[key] = $0 }
        }
    }

    /// §3/§4.5: when queued adoption bails because the active ID moved back by authority-only projection,
    /// nothing remains pending and the pane settles for the current ID instead of awaiting forever.
    func testQueuedAdoptionBailoutSettlesInsteadOfAwaitingForever() async throws {
        try await withRealObserverSavedTab { fixture in
            await fixture.gate.open()
            fixture.viewModel.setAgentModeActive(true)
            await fixture.viewModel.handleWorkspaceSwitch(fixture.workspace)
            if let outgoingLoad = fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask {
                await outgoingLoad.value
            }
            let incomingTabID = UUID()
            let incoming = WorkspaceModel(
                name: "Incoming",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: incomingTabID, name: "Incoming")],
                activeComposeTabID: incomingTabID
            )
            fixture.manager.workspaces.append(incoming)
            let adoption = AdoptionCompletion()
            fixture.viewModel.test_afterWorkspaceSwitchAdoptionCompleted = { owner in adoption.record(owner) }
            var queuedOwner: AgentWorkspaceSessionIndexStore.SessionIndexOwner?
            fixture.viewModel.test_afterWorkspaceSwitchAdoptionQueued = { owner in
                queuedOwner = owner
                // Real authority-only projection back to the outgoing workspace before adoption runs.
                fixture.manager.activeWorkspace = fixture.workspace
            }

            _ = await fixture.manager.switchWorkspace(to: incoming, saveState: false, reason: "queuedBailout")
            let owner = try XCTUnwrap(queuedOwner, "precondition: adoption queued")
            await adoption.wait(for: owner)

            XCTAssertEqual(owner.workspaceID, incoming.id)
            XCTAssertEqual(fixture.manager.activeWorkspaceID, fixture.workspace.id, "precondition: ID moved back")
            XCTAssertNotEqual(fixture.viewModel.sessionIndexOwner?.workspaceID, incoming.id, "precondition: adoption bailed")
            XCTAssertFalse(fixture.viewModel.hasPendingOwnerAdoption(forWorkspaceID: incoming.id))
            XCTAssertFalse(fixture.viewModel.hasPendingOwnerAdoption(forWorkspaceID: fixture.workspace.id))
            XCTAssertEqual(
                fixture.viewModel.ui.transcript.snapshot.paneTarget.owner,
                .settledUnowned(workspaceID: fixture.workspace.id, hasSelectedSavedBinding: true)
            )
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .unavailable(.workspaceUnavailable, retry: nil))
        }
    }
}

/// Snapshot publication at `makeTranscriptUISnapshot` → `AgentTranscriptUIStore.update(_:)` (§4.5):
/// content ownership travels with the published projection, status-only changes publish, identical
/// values deduplicate, and outgoing auxiliary state never survives target replacement.
@MainActor
final class AgentTranscriptPaneSnapshotPublicationTests: XCTestCase {
    func testSelectingCodexTabPreservesTheNativeAssistantBuffer() throws {
        let viewModel = AgentModeViewModel(
            testWorkspacePath: NSTemporaryDirectory(),
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) }
        )
        viewModel.test_setCurrentTabIDOverride(UUID())
        let session = viewModel.session(for: UUID())
        session.selectedAgent = .codexExec
        session.runState = .running
        let scope = CodexNativeSessionController.ItemScope(turnID: "turn", itemID: "assistant")
        session.pendingCodexAssistantScope = scope
        viewModel.codexCoordinator.test_enqueueAssistantDelta("Buffered reply", session: session)

        viewModel.test_setCurrentTabIDOverride(session.tabID)
        XCTAssertTrue(viewModel.canBuildOrPublishActiveTranscriptBindings(for: session))
        viewModel.applySessionToBindings(session)
        XCTAssertEqual(session.pendingAssistantDelta, "Buffered reply")
        XCTAssertTrue(session.items.isEmpty)

        viewModel.codexCoordinator.test_flushPendingAssistantDelta(session)
        XCTAssertEqual(session.items.map(\.text), ["Buffered reply"])
        let assistant = try XCTUnwrap(session.items.first)
        XCTAssertEqual(session.codexAssistantRowIDByScope[scope], assistant.id)
    }

    /// A loading frame published after a non-empty saved payload applied is not that scope's committed
    /// projection; content ownership is not re-guessed from the selected session.
    func testLoadingFrameAfterAppliedContentIsRestoringNotWelcome() async throws {
        try await withSavedSelectedTab { fixture in
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            saved.items = [AgentChatItemPersist(
                from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Saved content")
            )]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: XCTUnwrap(fixture.manager.activeWorkspace))
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .transcript, "precondition")

            fixture.viewModel.test_publishLoadingTranscriptPresentation(tabID: fixture.tabID)

            XCTAssertTrue(fixture.viewModel.ui.transcript.snapshot.presentation.workingRows.isEmpty, "precondition: loading frame")
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .restoring)
        }
    }
}

extension AgentTranscriptPaneSnapshotPublicationTests {
    /// §4.5: when the target is replaced (awaiting the incoming owner), the published snapshot carries
    /// none of the outgoing conversation's rows.
    func testTargetReplacementDropsOutgoingRowsFromPublishedSnapshot() async throws {
        for _ in 0 ..< 3 {
            try await assertTargetReplacementDropsOutgoingRowsFromPublishedSnapshot()
        }
    }

    private func assertTargetReplacementDropsOutgoingRowsFromPublishedSnapshot() async throws {
        try await withRealObserverSavedTab { fixture in
            var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
            saved.items = [AgentChatItemPersist(
                from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Outgoing content")
            )]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: fixture.workspace)
            XCTAssertNil(fixture.prompt.activeComposeTabID, "precondition: selection not yet published")
            await fixture.prompt.switchComposeTab(fixture.tabID)
            fixture.viewModel.setAgentModeActive(true)
            await fixture.viewModel.handleWorkspaceSwitch(fixture.workspace)
            // Activation queues the loader; its task does not exist yet when the workspace switch returns.
            // Hold preparation until that producer exists, then await the activation continuation too.
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertFalse(fixture.viewModel.ui.transcript.snapshot.presentation.workingRows.isEmpty, "precondition: outgoing rows")

            let incomingTabID = UUID()
            let incoming = WorkspaceModel(
                name: "Incoming",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: incomingTabID, name: "Incoming", activeAgentSessionID: UUID())],
                activeComposeTabID: incomingTabID
            )
            fixture.manager.workspaces.append(incoming)
            let switchGate = PrepareGate()
            fixture.manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { workspaceID in
                guard workspaceID == incoming.id else { return }
                try? await switchGate.hold()
            }
            let switchTask = Task { await fixture.manager.switchWorkspace(to: incoming, saveState: false, reason: "auxFilter") }
            await switchGate.waitUntilEntered()

            let snapshot = fixture.viewModel.ui.transcript.snapshot
            XCTAssertFalse(fixture.viewModel.activeTranscriptPresentation.workingRows.isEmpty, "outgoing backing projection is still populated")
            XCTAssertFalse(fixture.viewModel.activeTranscriptPresentation.visibleRows.isEmpty, "ownership filtering must not discard backing content")
            XCTAssertTrue(snapshot.archivedBlocks.isEmpty, "outgoing history is not authorized either")
            XCTAssertEqual(snapshot.paneTarget.owner, .awaitingOwner(workspaceID: incoming.id), "precondition: target replaced")
            XCTAssertTrue(snapshot.presentation.workingRows.isEmpty, "outgoing working rows dropped")
            XCTAssertTrue(snapshot.presentation.visibleRows.isEmpty, "outgoing visible rows dropped")

            // Make the outgoing writer refresh once more while the replacement owner is still pending.
            let revision = fixture.viewModel.activeTranscriptPresentation.revision
            fixture.viewModel.test_publishTranscriptPresentation(tabID: fixture.tabID, forceRevision: true)
            XCTAssertNotEqual(fixture.viewModel.activeTranscriptPresentation.revision, revision)
            XCTAssertFalse(fixture.viewModel.activeTranscriptPresentation.workingRows.isEmpty)
            let refreshed = fixture.viewModel.ui.transcript.snapshot
            XCTAssertEqual(refreshed.paneTarget.owner, .awaitingOwner(workspaceID: incoming.id))
            XCTAssertTrue(refreshed.presentation.workingRows.isEmpty)
            XCTAssertTrue(refreshed.presentation.visibleRows.isEmpty)
            XCTAssertTrue(refreshed.presentation.visibleBlocks.isEmpty)
            XCTAssertTrue(refreshed.renderEntries?.entries.isEmpty == true)

            await switchGate.open()
            _ = await switchTask.value
            fixture.manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
        }
    }
}

extension AgentTranscriptPaneSnapshotPublicationTests {
    /// §4.5 controls: an attempt-only status change publishes the new Retry identity; re-synchronizing
    /// identical facts publishes nothing.
    func testRetryIdentityChangePublishesAndIdenticalSyncDeduplicates() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let firstLoad = try XCTUnwrap(session.persistedLoadTask)
            await fixture.gate.open()
            await firstLoad.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            var firstMissingRetry: AgentTranscriptRetryTarget?
            if case let .unavailable(.missing, retry) = fixture.viewModel.ui.transcript.snapshot.panePresentation {
                firstMissingRetry = retry
            }
            let firstRetry = try XCTUnwrap(firstMissingRetry, "precondition: missing with Retry")

            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(firstRetry), .started)
            await fixture.gate.waitUntilEntered(count: 2)
            await session.persistedLoadTask?.value
            guard case let .unavailable(.missing, secondRetry?) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("expected missing again, got \(fixture.viewModel.ui.transcript.snapshot.panePresentation)")
            }
            XCTAssertNotEqual(secondRetry.attemptID, firstRetry.attemptID, "new Retry identity published")

            var publications = 0
            let subscription = fixture.viewModel.ui.transcript.observeSnapshotsForTesting(emitCurrent: false) { _ in
                publications += 1
            }
            fixture.viewModel.syncTranscriptUIState()
            fixture.viewModel.syncTranscriptUIState()
            subscription.cancel()
            XCTAssertEqual(publications, 0, "identical facts deduplicate")
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.1 teardown: window close drops the ephemeral presentation records and admitted attempts.
    func testWindowCloseDropsEphemeralPresentationRecords() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertNotNil(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID), "precondition: record")
            XCTAssertNotNil(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt, "precondition: attempt")

            await fixture.viewModel.prepareForWindowClose()

            XCTAssertTrue(fixture.viewModel.transcriptRestoration.records.isEmpty, "records dropped")
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.1 teardown: owner discard on a real workspace switch drops the discarded tabs' records/attempts.
    func testOwnerDiscardOnWorkspaceSwitchDropsDiscardedRecords() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertNotNil(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID), "precondition: record")

            let otherTabID = UUID()
            let other = WorkspaceModel(
                name: "Other",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: otherTabID, name: "Other")],
                activeComposeTabID: otherTabID
            )
            fixture.manager.workspaces.append(other)
            fixture.manager.activeWorkspace = other
            fixture.viewModel.test_setCurrentTabIDOverride(otherTabID)
            await fixture.viewModel.handleWorkspaceSwitch(other)

            XCTAssertNil(fixture.viewModel.sessions[fixture.tabID], "precondition: session discarded")
            XCTAssertNil(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID), "discarded record dropped")
            XCTAssertNil(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt, "discarded attempt dropped")
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.1 teardown: real compose-tab removal drops that tab's presentation record and attempt.
    func testComposeTabRemovalDropsItsPresentationRecord() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertNotNil(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID), "precondition: record")

            var workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            workspace.composeTabs.removeAll { $0.id == fixture.tabID }
            fixture.manager.workspaces = [workspace]
            fixture.manager.activeWorkspace = workspace
            _ = await fixture.viewModel.handleComposeTabsDidRemove([fixture.tabID], reason: .close, workspaceID: workspace.id)

            XCTAssertNil(fixture.viewModel.sessions[fixture.tabID], "precondition: session removed")
            XCTAssertNil(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID), "record dropped")
            XCTAssertNil(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt, "attempt dropped")
        }
    }
}

extension AgentTranscriptPaneSnapshotPublicationTests {
    /// §8 owning equality at the real store: with every legacy field (including transcript revision)
    /// identical, each single qualified pane change publishes once; the identical value never does.
    func testStorePublishesEachQualifiedPaneChangeWithIdenticalLegacyFields() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let base = fixture.viewModel.makeTranscriptUISnapshot()
            let target = base.paneTarget
            let scope = try XCTUnwrap(target.scope, "precondition: scoped production target")
            let binding = try XCTUnwrap(scope.binding, "precondition: bound production scope")
            let retry = AgentTranscriptRetryTarget(target: target, attemptID: UUID(), sourceItemsRevision: 1)
            let retryNewAttempt = AgentTranscriptRetryTarget(target: target, attemptID: UUID(), sourceItemsRevision: 1)
            // Same owner/tab/session object/session UUID; new binding nonce and transition only.
            let reboundTarget = AgentTranscriptPaneTarget(
                owner: target.owner,
                tabID: target.tabID,
                sessionActivationGeneration: target.sessionActivationGeneration,
                scope: AgentSessionPresentationScope(
                    owner: scope.owner,
                    tabID: scope.tabID,
                    sessionIdentity: scope.sessionIdentity,
                    binding: AgentPersistentSessionBindingIdentity(tabID: binding.tabID, sessionID: binding.sessionID),
                    bindingTransitionGeneration: scope.bindingTransitionGeneration &+ 1
                )
            )
            let regeneratedTarget = AgentTranscriptPaneTarget(
                owner: target.owner,
                tabID: target.tabID,
                sessionActivationGeneration: target.sessionActivationGeneration &+ 1,
                scope: target.scope
            )
            func variant(
                _ pane: AgentTranscriptPanePresentation,
                target paneTarget: AgentTranscriptPaneTarget? = nil
            ) -> AgentTranscriptUISnapshot {
                var copy = base
                copy.panePresentation = pane
                copy.paneTarget = paneTarget ?? target
                return copy
            }
            let sequence: [(String, AgentTranscriptUISnapshot)] = [
                ("status", variant(.restoring)),
                ("status to unavailable", variant(.unavailable(.missing, retry: retry))),
                ("reason only", variant(.unavailable(.loadFailed, retry: retry))),
                ("retry availability only", variant(.unavailable(.loadFailed, retry: nil))),
                ("retry restored", variant(.unavailable(.loadFailed, retry: retry))),
                ("attempt identity only", variant(.unavailable(.loadFailed, retry: retryNewAttempt))),
                ("status back to restoring", variant(.restoring)),
                ("binding incarnation only", variant(.restoring, target: reboundTarget)),
                ("original target restored", variant(.restoring)),
                ("activation generation only", variant(.restoring, target: regeneratedTarget))
            ]
            let store = AgentTranscriptUIStore()
            store.update(variant(.welcome))
            var targets: [AgentTranscriptPaneTarget] = []
            let targetSubscription = store.paneTargetChanges.sink { targets.append($0) }
            XCTAssertEqual(targets, [target], "Window titles need the current target on attachment")
            var publications = 0
            let subscription = store.observeSnapshotsForTesting(emitCurrent: false) { _ in publications += 1 }
            for (index, (label, snapshot)) in sequence.enumerated() {
                XCTAssertEqual(snapshot.presentationRevision, base.presentationRevision, "legacy revision identical")
                store.update(snapshot)
                XCTAssertEqual(publications, index + 1, "\(label) publishes once")
                store.update(snapshot)
                XCTAssertEqual(publications, index + 1, "\(label) identical repeat deduplicates")
            }
            subscription.cancel()
            targetSubscription.cancel()
            XCTAssertEqual(targets, [target, reboundTarget, target, regeneratedTarget], "Only target changes should refresh titles")
        }
    }
}

/// §5.5 shared selected-settlement facts for the sidebar join, from the same records/exits as the pane.
@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testSelectedSettlementIsPendingWhileLoadingAndSettledMissingAfterExit() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .pending, "loading is pending")
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)

            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .settled(.missing))
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §5.5: an applied payload settles the selected side only after the scope's projection commits.
    func testSelectedSettlementForAppliedPayloadWaitsForProjectionCommit() async throws {
        try await withSavedSelectedTab { fixture in
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date()),
                for: XCTUnwrap(fixture.manager.activeWorkspace)
            )
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome, "precondition: committed")

            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .settled(.payloadApplied))
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §4.3/§5.5: projection currency is independent of display precedence; with the applied scope's
    /// projection replaced by a loading frame, a current run (pane runningOrWaiting) leaves the selected
    /// side pending.
    func testSelectedSettlementPendingWhileAppliedProjectionUncommittedDuringRun() async throws {
        try await withSavedSelectedTab { fixture in
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date()),
                for: XCTUnwrap(fixture.manager.activeWorkspace)
            )
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .settled(.payloadApplied), "precondition")

            // Run first (its real hook republishes the committed projection), then replace the projection
            // with a scope-less loading frame: applied record, uncommitted projection, current run.
            session.runState = .running
            fixture.viewModel.test_publishLoadingTranscriptPresentation(tabID: fixture.tabID)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .runningOrWaiting, "precondition: run shown")
            let input = fixture.viewModel.transcriptPaneInput(tabID: fixture.tabID, session: session)
            XCTAssertNil(input.content, "precondition: no committed projection for the scope")
            var appliedForCurrentTarget = false
            if let record = input.record, record.scope == input.target.scope,
               case .settled(_, .payloadApplied) = record.phase
            {
                appliedForCurrentTarget = true
            }
            XCTAssertTrue(appliedForCurrentTarget, "precondition: applied record of the current target")

            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .pending, "projection uncommitted")
            session.runState = .idle
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §5.5: a deliberately created fresh selection settles the selected side immediately.
    func testSelectedSettlementForFreshChatIsSettledFresh() async throws {
        try await withSavedSelectedTab(bound: false) { fixture in
            let session = fixture.viewModel.session(for: fixture.tabID)
            _ = try XCTUnwrap(fixture.viewModel.test_ensureSessionBoundToTab(session))
            XCTAssertTrue(session.qualifiedRestorationReadiness.isCreating, "fresh creation remains unsaved")
            fixture.viewModel.markSessionAsFreshlyCreated(session)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome, "precondition")

            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .settled(.fresh))
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §5.5: an installed owner with no selected tab settles the selected side immediately.
    func testSelectedSettlementWithNoSelectionIsSettledNoSelection() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.test_setCurrentTabIDOverride(nil)
            XCTAssertNil(fixture.viewModel.currentTabID, "precondition: no selection")
            XCTAssertNotNil(fixture.viewModel.currentPaneOwner, "precondition: owner installed")

            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .settled(.noSelection))
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    private struct SettlementLoadFailure: Error {}

    /// §5.5: a real thrown load failure settles the selected side as load-failed.
    func testSelectedSettlementForThrownLoadFailureIsSettledLoadFailed() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.fail(SettlementLoadFailure())
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .settled(.loadFailed))
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §5.5: a current saved load cancelled with no successor settles the selected side as interrupted.
    func testSelectedSettlementForCancelledLoadIsSettledInterrupted() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .settled(.interrupted))
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §5.5: suppressed persistence settles the selected side as persistence-suppressed.
    func testSelectedSettlementForSuppressedPersistenceIsSettledSuppressed() async throws {
        try await withSavedSelectedTab(suppressPersistence: true) { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .settled(.persistenceSuppressed))
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    /// §5.5: a settled-unowned saved selection (authority-only projection) settles the selected side.
    func testSelectedSettlementForSettledUnownedWorkspaceIsWorkspaceUnavailable() async throws {
        try await withRealObserverSavedTab { fixture in
            await fixture.gate.open()
            fixture.viewModel.setAgentModeActive(true)
            await fixture.viewModel.handleWorkspaceSwitch(fixture.workspace)
            if let loadTask = fixture.viewModel.sessions[fixture.tabID]?.persistedLoadTask {
                await loadTask.value
            }
            let unownedTabID = UUID()
            let unowned = WorkspaceModel(
                name: "Unowned",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: unownedTabID, name: "Saved elsewhere", activeAgentSessionID: UUID())],
                activeComposeTabID: unownedTabID
            )
            fixture.manager.workspaces.append(unowned)
            fixture.manager.activeWorkspace = unowned
            XCTAssertEqual(
                fixture.viewModel.ui.transcript.snapshot.paneTarget.owner,
                .settledUnowned(workspaceID: unowned.id, hasSelectedSavedBinding: true),
                "precondition: settled-unowned target"
            )

            XCTAssertEqual(fixture.viewModel.selectedRestorationSettlement(), .settled(.workspaceUnavailable))
        }
    }
}

/// Index stream held at the real refresh consumer until the test opens it (no sleeps).
private func gatedSidebarIndexBuilders(
    _ gate: PrepareGate,
    entries: @escaping @Sendable () -> [UUID: AgentSessionIndexEntry] = { [:] }
) -> (AgentModeViewModel.SidebarPrioritizedIndexBuilder, AgentModeViewModel.SidebarIndexStreamBuilder) {
    (
        { _ in AgentSessionSidebarBuildResult(entriesBySessionID: [:], preferredSessionIDByTabID: [:]) },
        { _, _ in
            AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        try await gate.hold()
                        continuation.yield(AgentSessionSidebarBuildBatch(entriesBySessionID: entries(), preferredSessionIDByTabID: [:]))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    )
}

/// §5.2–5.6 through the real switch → index refresh → selected loader → sidebar consumers.
@MainActor
final class AgentSidebarRestoreStabilityTests: XCTestCase {
    private func installGatedIndex(_ gate: PrepareGate) -> (AgentModeViewModel) -> Void {
        { viewModel in
            let builders = gatedSidebarIndexBuilders(gate)
            viewModel.test_setSidebarIndexBuilders(prioritized: builders.0, stream: builders.1)
        }
    }

    private func displayedRows(_ fixture: Fixture) throws -> [AgentModeViewModel.SidebarSession] {
        let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
        return fixture.viewModel.filteredSidebarSessions(for: workspace.composeTabs, currentTabID: fixture.tabID, searchText: "")
    }

    func testIndexCompletionFirstStagesMetadataAndReleasesOnceSelectedSettles() async throws {
        let indexGate = PrepareGate()
        try await withSavedSelectedTab(beforeSwitch: installGatedIndex(indexGate)) { fixture in
            let viewModel = fixture.viewModel
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline, "captured at owner install")
            viewModel.setAgentModeActive(true)
            let activationGeneration = viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.selected.isSettled, false)

            await indexGate.open()
            await viewModel.test_waitForSessionListCacheRefresh()
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.index.isTerminal, true, "terminal metadata staged")
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline, "index completion alone does not release")
            XCTAssertFalse(viewModel.test_ownerValidatedSessionListCacheReady, "readiness waits for the join")
            XCTAssertNotNil(try displayedRows(fixture).first?.restorationDateBucket, "baseline positions displayed rows")

            let loadTask = try XCTUnwrap(viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertNil(viewModel.test_ownerValidatedSidebarRestoreJoin)
            XCTAssertNil(viewModel.test_ownerValidatedSidebarRestoreBaseline)
            XCTAssertTrue(viewModel.test_ownerValidatedSessionListCacheReady)
            XCTAssertNil(try displayedRows(fixture).first?.restorationDateBucket, "settled rows use ordinary headings")
        }
        await indexGate.open()
    }

    func testSelectedSettlementFirstWaitsForIndexTerminalBeforeRelease() async throws {
        let indexGate = PrepareGate()
        try await withSavedSelectedTab(beforeSwitch: installGatedIndex(indexGate)) { fixture in
            let viewModel = fixture.viewModel
            viewModel.setAgentModeActive(true)
            let activationGeneration = viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.selected, .settled(.restoration(.missing)))
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline, "selected settlement alone does not release")

            await indexGate.open()
            await viewModel.test_waitForSessionListCacheRefresh()
            XCTAssertNil(viewModel.test_ownerValidatedSidebarRestoreBaseline)
            XCTAssertTrue(viewModel.test_ownerValidatedSessionListCacheReady)
        }
        await indexGate.open()
    }

    func testInactiveAtInstallDoesNotSettleSelectedSideUntilActivationRestores() async throws {
        let indexGate = PrepareGate()
        try await withSavedSelectedTab(beforeSwitch: installGatedIndex(indexGate)) { fixture in
            let viewModel = fixture.viewModel
            // The launch switch can install the owner before the Agent view activates.
            await indexGate.open()
            await viewModel.test_waitForSessionListCacheRefresh()
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.index.isTerminal, true)
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.selected.isSettled, false)
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline)

            viewModel.setAgentModeActive(true)
            let activationGeneration = viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            await viewModel.test_waitForSessionListCacheRefresh()
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline, "activation refresh transfers, never releases early")
            let loadTask = try XCTUnwrap(viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertNil(viewModel.test_ownerValidatedSidebarRestoreBaseline)
        }
        await indexGate.open()
    }

    func testAgentModeOffDuringPendingJoinDefersUntilReactivationWithoutRelease() async throws {
        let indexGate = PrepareGate()
        try await withSavedSelectedTab(beforeSwitch: installGatedIndex(indexGate)) { fixture in
            let viewModel = fixture.viewModel
            viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            viewModel.setAgentModeActive(false)
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.index, .deferred(.agentModeInactive))
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.selected, .settled(.notPresented))
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline, "deferred-inactive is not terminal")

            viewModel.setAgentModeActive(true)
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.index.isTerminal, false, "reactivation adopts a new token")
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline)
            await indexGate.open()
            await viewModel.test_waitForSessionListCacheRefresh()
            XCTAssertNil(viewModel.test_ownerValidatedSidebarRestoreBaseline)
            await fixture.gate.open()
        }
        await indexGate.open()
    }

    func testDeactivationAfterIndexFirstKeepsBaselineAndReadinessFalse() async throws {
        let indexGate = PrepareGate()
        try await withSavedSelectedTab(beforeSwitch: installGatedIndex(indexGate)) { fixture in
            let viewModel = fixture.viewModel
            viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            await indexGate.open()
            await viewModel.test_waitForSessionListCacheRefresh()
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.index.isTerminal, true, "precondition: staged")
            viewModel.setAgentModeActive(false)
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.index, .deferred(.agentModeInactive))
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline)
            XCTAssertFalse(viewModel.test_ownerValidatedSessionListCacheReady, "no readiness while disabled")
            viewModel.setAgentModeActive(true)
            await viewModel.test_waitForSessionListCacheRefresh()
            XCTAssertNil(viewModel.test_ownerValidatedSidebarRestoreBaseline, "the same owner's replacement refresh releases")
            XCTAssertTrue(viewModel.test_ownerValidatedSessionListCacheReady)
            await fixture.gate.open()
        }
        await indexGate.open()
    }

    func testExplicitSelectionChangeAfterSwitchSettlesInitialBarrier() async throws {
        let indexGate = PrepareGate()
        try await withSavedSelectedTab(beforeSwitch: installGatedIndex(indexGate)) { fixture in
            let viewModel = fixture.viewModel
            viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            viewModel.test_setCurrentTabIDOverride(UUID())
            viewModel.syncTranscriptUIState()
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.selected, .settled(.selectionChanged))
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline, "index side still pending")
            await indexGate.open()
            await viewModel.test_waitForSessionListCacheRefresh()
            XCTAssertNil(viewModel.test_ownerValidatedSidebarRestoreBaseline)
            viewModel.test_setCurrentTabIDOverride(fixture.tabID)
            await fixture.gate.open()
        }
        await indexGate.open()
    }

    func testClearAndSourceMutationsPreserveBaselineCoverage() async throws {
        let indexGate = PrepareGate()
        try await withSavedSelectedTab(bound: false, beforeSwitch: installGatedIndex(indexGate)) { fixture in
            let viewModel = fixture.viewModel
            viewModel.setAgentModeActive(true)
            let revision = try XCTUnwrap(viewModel.test_ownerValidatedSidebarRestoreBaseline?.revision)
            let session = viewModel.session(for: fixture.tabID)
            _ = try XCTUnwrap(viewModel.test_ensureSessionBoundToTab(session))
            viewModel.clearChat(tabID: fixture.tabID)
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreBaseline?.revision, revision, "user mutations never drop coverage")
            await indexGate.open()
        }
        await indexGate.open()
    }

    func testWindowTeardownDropsJoinAndBaseline() async throws {
        let indexGate = PrepareGate()
        try await withSavedSelectedTab(beforeSwitch: installGatedIndex(indexGate)) { fixture in
            XCTAssertNotNil(fixture.viewModel.test_ownerValidatedSidebarRestoreBaseline)
            await indexGate.open()
            await fixture.viewModel.prepareForWindowClose()
            XCTAssertNil(fixture.viewModel.sidebarRestoreBaseline)
            XCTAssertNil(fixture.viewModel.test_ownerValidatedSidebarRestoreJoin)
        }
        await indexGate.open()
    }

    /// §5.6 through the actual delegate → sidebar UI seam: the final index terminal publishes exactly
    /// one sidebar snapshot, and that snapshot already observes final index, readiness and no baseline.
    func testReleasePublishesExactlyOneCoherentSidebarSnapshotThroughVMDelegate() async throws {
        let indexGate = PrepareGate()
        try await withSavedSelectedTab(beforeSwitch: installGatedIndex(indexGate)) { fixture in
            let viewModel = fixture.viewModel
            viewModel.setAgentModeActive(true)
            let activationGeneration = viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let loadTask = try XCTUnwrap(viewModel.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.selected.isSettled, true, "precondition")
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline, "precondition: index pending")

            struct Observed: Equatable {
                let rowContentRevision: Int
                let baselineReleased: Bool
                let ready: Bool
                let displayedBuckets: [AgentSidebarDateSectionBucket?]
            }
            var observed: [Observed] = []
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            let subscription = viewModel.ui.sessionSidebar.observeSnapshotsForTesting(emitCurrent: false) { snapshot in
                observed.append(Observed(
                    rowContentRevision: snapshot.rowContentRevision,
                    baselineReleased: viewModel.test_ownerValidatedSidebarRestoreBaseline == nil,
                    ready: viewModel.test_ownerValidatedSessionListCacheReady,
                    displayedBuckets: viewModel.filteredSidebarSessions(
                        for: workspace.composeTabs,
                        currentTabID: fixture.tabID,
                        searchText: ""
                    ).map(\.restorationDateBucket)
                ))
            }
            defer { subscription.cancel() }
            let revisionBefore = viewModel.ui.sessionSidebar.snapshot.rowContentRevision

            await indexGate.open()
            await viewModel.test_waitForSessionListCacheRefresh()

            XCTAssertEqual(observed.count, 1, "exactly one sidebar UI publication for the release: \(observed)")
            XCTAssertEqual(observed.first, Observed(
                rowContentRevision: revisionBefore + 1,
                baselineReleased: true,
                ready: true,
                displayedBuckets: [nil]
            ))
        }
        await indexGate.open()
    }

    /// §5.5: index entries never bind a live session (`explicitActiveSessionID` excludes the index and
    /// `session(for:)` returns the existing live session first), so an initially unbound selected tab's
    /// live session only gains a saved binding through an explicit install — a same-tab rebind once
    /// discovery completed. It settles the barrier instead of waiting on an attempt nothing will start.
    func testInitiallyUnboundTabExplicitSavedBindingAfterDiscoverySettlesWithoutStranding() async throws {
        let indexGate = PrepareGate()
        try await withSavedSelectedTab(bound: false, beforeSwitch: installGatedIndex(indexGate)) { fixture in
            do {
                let viewModel = fixture.viewModel
                let join = try XCTUnwrap(viewModel.test_ownerValidatedSidebarRestoreJoin)
                XCTAssertNil(join.initialBindingID, "precondition: unbound at install")
                XCTAssertFalse(join.selected.isSettled, "precondition: inactive at install does not settle")
                let session = viewModel.session(for: fixture.tabID)
                XCTAssertNotNil(viewModel.test_installPersistentSessionBinding(sessionID: fixture.sessionID, on: session))

                viewModel.setAgentModeActive(true)
                viewModel.syncTranscriptUIState()
                XCTAssertNil(session.persistedLoadTask, "precondition: no attempt starts for the installed binding")
                XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreJoin?.selected, .settled(.bindingChanged))
                XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline, "index side still pending")

                await indexGate.open()
                await viewModel.test_waitForSessionListCacheRefresh()
                XCTAssertNil(viewModel.test_ownerValidatedSidebarRestoreBaseline, "released, never stranded")
                XCTAssertTrue(viewModel.test_ownerValidatedSessionListCacheReady)
            } catch {
                await indexGate.open()
                throw error
            }
        }
        await indexGate.open()
    }

    /// §5.5: a System launch deferral declined while a real switch is in flight, followed by the switch
    /// being cancelled and recovered to System without any switch notification (the System owner survives),
    /// must not leave the join waiting on a deferral nothing will ever start. (Cancelling after the
    /// incoming ID publishes instead re-notifies and installs a fresh owner, discarding the old join.)
    func testOwnerPendingSidebarProjectionShowsNoOutgoingRowsOrTargetHeadings() async throws {
        try await withRealObserverSavedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            await fixture.viewModel.handleWorkspaceSwitch(fixture.workspace)
            await fixture.gate.waitUntilEntered()
            await fixture.gate.open()
            let incomingTabID = UUID()
            let incoming = WorkspaceModel(
                name: "Incoming",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: incomingTabID, name: "Incoming", activeAgentSessionID: UUID())],
                activeComposeTabID: incomingTabID
            )
            fixture.manager.workspaces.append(incoming)
            let switchGate = PrepareGate()
            fixture.manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting { workspaceID in
                guard workspaceID == incoming.id else { return }
                try? await switchGate.hold()
            }
            // The incoming index may finish before switchWorkspace returns. Hold it
            // until we have observed the new owner's transient restore baseline.
            let indexGate = PrepareGate()
            installGatedIndex(indexGate)(fixture.viewModel)
            let switchTask = Task { await fixture.manager.switchWorkspace(to: incoming, saveState: false, reason: "sidebarOwnerPending") }
            await switchGate.waitUntilEntered()

            let viewModel = fixture.viewModel
            XCTAssertTrue(viewModel.isSidebarOwnerPending)
            XCTAssertTrue(viewModel.lastPublishedSidebarOwnerPending, "propagated from the pane publication point")
            let archived = StashedTab(id: UUID(), tab: ComposeTabState(name: "Archived", activeAgentSessionID: UUID()), stashedAt: Date())
            let projection = viewModel.sidebarListProjection(
                workspaceID: incoming.id,
                composeTabs: incoming.composeTabs,
                stashedTabs: [archived],
                currentTabID: incomingTabID,
                sidebarSnapshot: viewModel.ui.sessionSidebar.snapshot,
                archivedSessionsExpanded: true,
                showComposeTabsWithoutAgentSessions: true
            )
            XCTAssertTrue(projection.isOwnerPending)
            XCTAssertTrue(projection.filteredSessions.isEmpty, "no outgoing or target rows")
            XCTAssertTrue(projection.renderedActiveRows.isEmpty, "no rendered active rows")
            XCTAssertTrue(projection.archivedSessionTabsForRows.isEmpty, "no archived rows")
            XCTAssertTrue(projection.renderedArchivedRows.isEmpty, "no rendered archived rows")
            XCTAssertTrue(projection.renderedSelectionOrder.isEmpty, "no navigation targets")
            XCTAssertTrue(AgentSidebarDateSectionBuilder.activeSections(for: projection.filteredSessions).isEmpty)
            XCTAssertEqual(
                viewModel.sidebarCollapseAllState(for: incoming.composeTabs, currentTabID: incomingTabID, searchText: ""),
                .unavailable
            )

            await switchGate.open()
            _ = await switchTask.value
            fixture.manager.setWorkspaceRootHydrationWillSpawnHandlerForTesting(nil)
            XCTAssertFalse(viewModel.isSidebarOwnerPending)
            XCTAssertEqual(viewModel.test_ownerValidatedSidebarRestoreBaseline?.owner.workspaceID, incoming.id)
            XCTAssertNotNil(viewModel.test_ownerValidatedSidebarRestoreBaseline?.entries[incomingTabID])
            await indexGate.open()
            await viewModel.test_waitForSessionListCacheRefresh()
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testRejectedMCPRebindPreservesTranscriptAndPendingApproval() async throws {
        try await withSavedSelectedTab { fixture in
            let vm = fixture.viewModel
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            var saved = AgentSession(id: fixture.sessionID, name: "Existing", savedAt: Date())
            saved.composeTabID = fixture.tabID
            saved.items = [AgentChatItemPersist(from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Keep this transcript"))]
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
            vm.setAgentModeActive(true)
            let activation = vm.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(vm.sessions[fixture.tabID])
            let load = try XCTUnwrap(session.persistedLoadTask)
            await fixture.gate.open()
            await load.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activation)
            let before = vm.makeTranscriptUISnapshot()
            XCTAssertEqual(before.panePresentation, .transcript)
            XCTAssertFalse(before.presentation.workingRows.isEmpty)
            let binding = session.persistentSessionBindingIdentity
            let transition = session.bindingTransitionGeneration
            let approval = AgentApprovalRequest(
                requestID: .codex(.fixture(.int(7))), method: "item/commandExecution/requestApproval",
                kind: .commandExecution, threadID: "thread", turnID: "turn", itemID: "pending"
            )
            let incomingID = UUID()
            var incoming = AgentSession(id: incomingID, name: "Incoming", savedAt: Date())
            incoming.composeTabID = fixture.tabID
            _ = try await AgentSessionDataService.shared.saveAgentSession(incoming, for: workspace)
            let rebindGate = PrepareGate()
            let prepared = expectation(description: "Routed rebind reaches payload preparation")
            await AgentSessionDataService.shared.test_setAfterHydrationPrepareHook { id in
                if id == incomingID {
                    prepared.fulfill()
                    try await rebindGate.hold()
                }
            }
            // Introduce the approval only after preparation is held. A pending approval before
            // admission legitimately makes the run active when approval sync projects a snapshot,
            // so that setup could refuse before the gate and leave this test waiting forever.
            let routed = Task { await vm.activateRoutedAgentSession(tabID: fixture.tabID, sessionID: incomingID, workspace: workspace) }
            // PrepareGate.open is sticky, including when this expectation resumes before
            // the actor registers hold(); do not reintroduce an unbounded entry wait here.
            await fulfillment(of: [prepared], timeout: 3)
            XCTAssertTrue(session.bindingTransitionInProgress)
            session.enqueuePendingApproval(approval)
            // Deliver the approval observer's urgent refresh while the target is reserved.
            let permissions = vm.interactionRuntime
            permissions.applyApprovalSnapshot(
                .init(scope: permissions.approvalScope(for: session), autoEditEnabled: session.autoEditEnabled, pendingReview: nil),
                to: session
            )
            XCTAssertEqual(session.runState, .waitingForApproval)
            await rebindGate.open()
            let result = await routed.value
            XCTAssertEqual(result, .blockedByActiveDifferentSession)
            XCTAssertGreaterThan(session.bindingTransitionGeneration, transition)
            XCTAssertEqual(session.persistentSessionBindingIdentity, binding)
            XCTAssertFalse(session.bindingTransitionInProgress)
            XCTAssertEqual(session.pendingApproval?.id, approval.id)
            XCTAssertEqual(vm.pendingApproval?.id, approval.id)
            let after = vm.makeTranscriptUISnapshot()
            XCTAssertEqual(after.panePresentation, .transcript)
            XCTAssertEqual(after.presentation.workingRows.map(\.id), before.presentation.workingRows.map(\.id))
            XCTAssertEqual(vm.ui.transcript.snapshot.presentation.workingRows.map(\.id), before.presentation.workingRows.map(\.id))
            XCTAssertTrue(after.isHydrated)
            XCTAssertEqual(session.items.map(\.text), ["Keep this transcript"])
            session.clearPendingApprovals()
            session.runState = .idle
        }
    }
}

@MainActor
extension AgentSidebarRestoreStabilityTests {
    func testDeadlineUnfreezesNestedSortedRowsWhileSelectedRestoreNeverSettles() async throws {
        let deadline = PrepareGate()
        let parentTabID = UUID()
        let parentSessionID = UUID()
        try await withSavedSelectedTab(additionalTabs: [ComposeTabState(id: parentTabID, name: "Parent", activeAgentSessionID: parentSessionID)], beforeSwitch: { vm in
            let store = AgentWorkspaceSessionIndexStore(perfRecorder: vm.perfRecorder, restorationDeadlineWait: { try await deadline.hold() })
            store.delegate = vm
            vm.sessionIndexStore = store
            guard let manager = vm.workspaceManager, let workspace = manager.activeWorkspace,
                  let childTabID = workspace.activeComposeTabID,
                  let childSessionID = workspace.composeTabs.first?.activeAgentSessionID else { return XCTFail("fixture owner") }
            func entry(_ session: UUID, _ tab: UUID, parent: UUID?, date: Double) -> AgentSessionIndexEntry {
                AgentSessionIndexEntry(id: session, tabID: tab, name: "Thread", lastUserMessageAt: Date(timeIntervalSince1970: date), savedAt: Date(timeIntervalSince1970: date), lastRunStateRaw: nil, itemCount: 1, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil, autoEditEnabled: false, parentSessionID: parent, hasUnknownConversationContent: false, isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: [])
            }
            let entries = [childSessionID: entry(childSessionID, childTabID, parent: parentSessionID, date: 200), parentSessionID: entry(parentSessionID, parentTabID, parent: nil, date: 100)]
            vm.test_setSidebarIndexBuilders(
                prioritized: { _ in AgentSessionSidebarBuildResult(entriesBySessionID: entries, preferredSessionIDByTabID: [:]) },
                stream: { _, _ in AsyncThrowingStream { continuation in
                    continuation.yield(AgentSessionSidebarBuildBatch(entriesBySessionID: entries, preferredSessionIDByTabID: [:]))
                    continuation.finish()
                } }
            )
        }) { fixture in
            let vm = fixture.viewModel
            vm.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            await vm.test_waitForSessionListCacheRefresh()
            XCTAssertNotNil(vm.test_ownerValidatedSidebarRestoreBaseline)
            XCTAssertEqual(vm.test_ownerValidatedSidebarRestoreJoin?.selected.isSettled, false)
            let newTabID = UUID()
            var workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            workspace.composeTabs.append(ComposeTabState(id: newTabID, name: "Newest"))
            fixture.manager.workspaces = [workspace]
            fixture.manager.activeWorkspace = workspace
            vm.syncSidebarUIState(refresh: true, sidebarTabs: workspace.composeTabs)
            @MainActor func displayedChatRows() -> [AgentModeViewModel.SidebarSession] {
                vm.sidebarListProjection(
                    workspaceID: workspace.id, composeTabs: workspace.composeTabs, stashedTabs: [],
                    currentTabID: fixture.tabID, sidebarSnapshot: vm.ui.sessionSidebar.snapshot,
                    archivedSessionsExpanded: false, showComposeTabsWithoutAgentSessions: true
                ).filteredSessions
            }
            let frozen = displayedChatRows()
            XCTAssertEqual(frozen.last?.tabID, newTabID, "baseline appends new chat")
            XCTAssertTrue(frozen.allSatisfy { $0.depth == 0 })
            let released = expectation(description: "deadline publishes unfrozen projection")
            released.assertForOverFulfill = false
            let subscription = vm.ui.sessionSidebar.observeSnapshotsForTesting(emitCurrent: false) { _ in
                if vm.test_ownerValidatedSidebarRestoreBaseline == nil { released.fulfill() }
            }
            await deadline.open()
            await fulfillment(of: [released], timeout: 1)
            subscription.cancel()
            XCTAssertNil(vm.test_ownerValidatedSidebarRestoreBaseline)
            XCTAssertNil(vm.test_ownerValidatedSidebarRestoreJoin)
            let rows = displayedChatRows()
            XCTAssertEqual(rows.first?.tabID, newTabID, "new chat sorts rather than appends")
            XCTAssertEqual(rows.first { $0.tabID == fixture.tabID }?.depth, 1, "saved child nests under parent")
            XCTAssertEqual(rows.first { $0.tabID == parentTabID }?.hasThreadChildren, true)
            XCTAssertEqual(vm.makeTranscriptUISnapshot().panePresentation, .restoring, "deadline does not fake transcript settlement")
            let load = try XCTUnwrap(vm.sessions[fixture.tabID]?.persistedLoadTask)
            await fixture.gate.open()
            await load.value
            XCTAssertNil(vm.test_ownerValidatedSidebarRestoreBaseline, "late completion never refreezes")
        }
        await deadline.open()
    }
}

@MainActor
extension AgentSidebarRestoreStabilityTests {
    /// The actual refresh stream never finishes before expiry. Selected projection may be settled
    /// or remain held too; neither can make the positional baseline permanent.
    func testDeadlineUnfreezesRealPendingIndexWithSettledOrPendingSelectedRestore() async throws {
        for selectedSettled in [true, false] {
            let deadline = PrepareGate()
            let indexGate = PrepareGate()
            let parentTabID = UUID()
            let parentSessionID = UUID()
            let oldProducerFinished = expectation(description: "held index producer drained")
            oldProducerFinished.assertForOverFulfill = false
            try await withSavedSelectedTab(
                additionalTabs: [ComposeTabState(id: parentTabID, name: "Parent", activeAgentSessionID: parentSessionID)],
                beforeSwitch: { vm in
                    let store = AgentWorkspaceSessionIndexStore(perfRecorder: vm.perfRecorder, restorationDeadlineWait: { try await deadline.hold() })
                    store.delegate = vm
                    vm.sessionIndexStore = store
                    guard let workspace = vm.workspaceManager?.activeWorkspace,
                          let childTabID = workspace.activeComposeTabID,
                          let childSessionID = workspace.composeTabs.first?.activeAgentSessionID else { return XCTFail("fixture owner") }
                    func entry(_ id: UUID, _ tab: UUID, parent: UUID?) -> AgentSessionIndexEntry {
                        AgentSessionIndexEntry(id: id, tabID: tab, name: "Provisional", lastUserMessageAt: Date(timeIntervalSince1970: 100), savedAt: Date(timeIntervalSince1970: 100), lastRunStateRaw: nil, itemCount: 1, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil, autoEditEnabled: false, parentSessionID: parent, hasUnknownConversationContent: false, isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: [])
                    }
                    let entries = [childSessionID: entry(childSessionID, childTabID, parent: parentSessionID), parentSessionID: entry(parentSessionID, parentTabID, parent: nil)]
                    vm.test_setSidebarIndexBuilders(
                        prioritized: { _ in AgentSessionSidebarBuildResult(entriesBySessionID: entries, preferredSessionIDByTabID: [:]) },
                        stream: { _, _ in AsyncThrowingStream { continuation in
                            let task = Task {
                                do {
                                    try await indexGate.hold()
                                    continuation.yield(AgentSessionSidebarBuildBatch(entriesBySessionID: entries, preferredSessionIDByTabID: [:]))
                                    continuation.finish()
                                } catch { continuation.finish(throwing: error) }
                                oldProducerFinished.fulfill()
                            }
                            continuation.onTermination = { _ in task.cancel() }
                        } }
                    )
                }
            ) { fixture in
                let vm = fixture.viewModel
                let workspaceBefore = try XCTUnwrap(fixture.manager.activeWorkspace)
                var saved = AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date())
                saved.composeTabID = fixture.tabID
                saved.parentSessionID = parentSessionID
                saved.items = [AgentChatItemPersist(from: AgentChatItem(id: UUID(), timestamp: Date(), kind: .user, text: "Saved rows"))]
                _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspaceBefore)
                vm.setAgentModeActive(true)
                let activation = vm.test_sessionActivationGeneration
                await fixture.gate.waitUntilEntered()
                await indexGate.waitUntilEntered()
                let load = try XCTUnwrap(vm.sessions[fixture.tabID]?.persistedLoadTask)
                if selectedSettled {
                    await fixture.gate.open()
                    await load.value
                    await fixture.completions.wait(tabID: fixture.tabID, generation: activation)
                }
                XCTAssertEqual(vm.test_ownerValidatedSidebarRestoreJoin?.selected.isSettled, selectedSettled)
                XCTAssertEqual(vm.test_ownerValidatedSidebarRestoreJoin?.index.isTerminal, false)
                XCTAssertFalse(vm.test_ownerValidatedSessionListCacheReady)
                let newTabID = UUID()
                var workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
                workspace.composeTabs.append(ComposeTabState(id: newTabID, name: "Newest"))
                fixture.manager.workspaces = [workspace]
                fixture.manager.activeWorkspace = workspace
                vm.syncSidebarUIState(refresh: true, sidebarTabs: workspace.composeTabs)
                @MainActor func displayedRows() -> [AgentModeViewModel.SidebarSession] {
                    vm.sidebarListProjection(
                        workspaceID: workspace.id, composeTabs: workspace.composeTabs, stashedTabs: [],
                        currentTabID: fixture.tabID, sidebarSnapshot: vm.ui.sessionSidebar.snapshot,
                        archivedSessionsExpanded: false, showComposeTabsWithoutAgentSessions: true
                    ).filteredSessions
                }
                XCTAssertEqual(displayedRows().last?.tabID, newTabID)
                XCTAssertTrue(displayedRows().allSatisfy { $0.depth == 0 })
                let released = expectation(description: "pending-index deadline release")
                let subscription = vm.ui.sessionSidebar.observeSnapshotsForTesting(emitCurrent: false) { _ in
                    if vm.test_ownerValidatedSidebarRestoreBaseline == nil { released.fulfill() }
                }
                await deadline.open()
                await fulfillment(of: [released], timeout: 1)
                subscription.cancel()
                XCTAssertNil(vm.test_ownerValidatedSidebarRestoreBaseline)
                XCTAssertNil(vm.test_ownerValidatedSidebarRestoreJoin)
                XCTAssertFalse(vm.test_ownerValidatedSessionListCacheReady, "expiry cannot claim index success")
                XCTAssertEqual(displayedRows().first?.tabID, newTabID)
                XCTAssertEqual(displayedRows().first { $0.tabID == fixture.tabID }?.depth, 1)
                XCTAssertEqual(displayedRows().first { $0.tabID == parentTabID }?.hasThreadChildren, true)
                if !selectedSettled {
                    XCTAssertEqual(vm.makeTranscriptUISnapshot().panePresentation, .restoring, "neither producer was settled by expiry")
                }
                if selectedSettled {
                    // Valid late completion goes through the real VM token/owner path.
                    await indexGate.open()
                    await fulfillment(of: [oldProducerFinished], timeout: 1)
                    await vm.test_waitForSessionListCacheRefresh()
                    XCTAssertTrue(vm.test_ownerValidatedSessionListCacheReady)
                    XCTAssertEqual(vm.sessionIndexStore.ownerValidatedSessionIndex[fixture.sessionID]?.parentSessionID, parentSessionID)
                } else {
                    // Replace the still-held refresh; a canceled old stream may not undo the new
                    // projection or readiness after the deadline has removed its join.
                    vm.setAgentModeActive(false)
                    let replacement = AgentSessionIndexEntry(id: fixture.sessionID, tabID: fixture.tabID, name: "Replacement", lastUserMessageAt: Date(), savedAt: Date(), lastRunStateRaw: nil, itemCount: 1, agentKindRaw: nil, agentModelRaw: nil, agentReasoningEffortRaw: nil, autoEditEnabled: false, parentSessionID: parentSessionID, hasUnknownConversationContent: false, isMCPOriginated: false, worktreeBindingSummaries: [], activeWorktreeMergeSummaries: [])
                    vm.test_setSidebarIndexBuilders(
                        prioritized: { _ in AgentSessionSidebarBuildResult(entriesBySessionID: [replacement.id: replacement], preferredSessionIDByTabID: [:]) },
                        stream: { _, _ in AsyncThrowingStream { continuation in
                            continuation.yield(AgentSessionSidebarBuildBatch(entriesBySessionID: [replacement.id: replacement], preferredSessionIDByTabID: [:]))
                            continuation.finish()
                        } }
                    )
                    vm.setAgentModeActive(true)
                    await vm.test_waitForSessionListCacheRefresh()
                    XCTAssertTrue(vm.test_ownerValidatedSessionListCacheReady)
                    await indexGate.open()
                    await fulfillment(of: [oldProducerFinished], timeout: 1)
                    await vm.test_waitForSessionListCacheRefresh()
                    XCTAssertTrue(vm.test_ownerValidatedSessionListCacheReady)
                    XCTAssertEqual(vm.sessionIndexStore.ownerValidatedSessionIndex[fixture.sessionID]?.name, "Replacement", "old full batch cannot overwrite successor metadata")
                }
                await fixture.gate.open()
                await load.value
                XCTAssertNil(vm.test_ownerValidatedSidebarRestoreBaseline, "late producers never rearm positional restoration")
            }
            await deadline.open()
            await indexGate.open()
        }
    }
}

/// Gate the real scheduled cleanup without involving a provider process or a wall-clock delay.
@MainActor
private final class RestorationCleanupDrainDelegate: WorkspaceSwitchSessionProviderDelegate {
    let gate = PrepareGate()
    private(set) var didFinishTeardown = false

    func teardownMCPControlForDiscardedSession(
        _ session: AgentTabSession,
        cleanupSessionStore: Bool,
        publishChanges: Bool,
        deactivateLiveControlContext: Bool
    ) async {
        try? await gate.hold()
        didFinishTeardown = true
    }

    func cleanupMCPRunRoutingForDiscardedSession(
        boundSessionID: UUID?,
        liveSession: AgentTabSession,
        explicitRunID: UUID?,
        reason: String
    ) async {}
}

extension AgentTranscriptRestorationLifecycleTests {
    func testCleanupDrainExpiredDeadlineReportsTimeoutAndStillDrainsAfterRelease() async throws {
        try await withRealObserverSavedTab { fixture in
            let provider = fixture.viewModel.workspaceSwitchProvider
            let originalDelegate = provider.delegate
            let delegate = RestorationCleanupDrainDelegate()
            provider.delegate = delegate
            defer { provider.delegate = originalDelegate }
            let session = AgentTabSession(tabID: UUID())
            provider.scheduleBackgroundCleanup(targets: [WorkspaceSwitchSessionCleanupTarget(
                tabID: session.tabID,
                session: session,
                boundSessionID: nil,
                runIDs: [],
                provider: nil,
                acpController: nil,
                detachedClaude: nil,
                detachedCodex: nil
            )], reason: "restoration_drain_regression")
            await delegate.gate.waitUntilEntered()

            // No suspension is needed to recognize an already-expired budget. Releasing
            // on the next actor turn also bounds the old timer-race implementation: it
            // incorrectly accepts cleanup completed *after* expiry (or throws cancellation).
            let release = Task { await delegate.gate.open() }
            do {
                try await provider.test_drainBackgroundCleanup(timeoutNanoseconds: 0)
                XCTFail("An unfinished cleanup with an expired budget must report timeout")
            } catch let error as AgentModeWorkspaceSwitchCleanupDrainTimeoutError {
                XCTAssertEqual(error.timeoutNanoseconds, 0)
            } catch {
                XCTFail("Expected cleanup timeout, not \(error)")
            }
            XCTAssertFalse(delegate.didFinishTeardown, "Expiry must return without joining the still-pending cleanup")
            await release.value
            try await provider.test_drainBackgroundCleanup(timeoutNanoseconds: 5_000_000_000)
            XCTAssertTrue(provider.test_backgroundCleanupDrainTasks.isEmpty, "Timeout must not cancel or lose the cleanup")
        }
    }
}

@MainActor
extension AgentTranscriptRestorationLifecycleTests {
    func testAutomaticAttemptCaptureFailureSettlesPresentationAndReadiness() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            let session = fixture.viewModel.session(for: fixture.tabID)
            XCTAssertEqual(session.persistentSessionBindingIdentity?.sessionID, fixture.sessionID)
            XCTAssertFalse(session.hasLoadedPersistedState)

            let competingScope = AgentSessionRuntimeStore.shared.makeScope()
            let competingSession = competingScope.makeSession(tabID: UUID())
            competingSession.installPersistentSessionBinding(
                .init(tabID: competingSession.tabID, sessionID: fixture.sessionID, workspaceID: workspace.id)
            )
            competingScope.replaceSessions([competingSession.tabID: competingSession])
            defer { competingScope.replaceSessions([:]) }

            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertNil(session.persistedLoadTask, "no loader task should start when Attempt.capture returns nil")
            XCTAssertTrue(session.hasLoadedPersistedState)
            guard case .terminal(_, .loadFailed) = session.qualifiedRestorationReadiness else {
                return XCTFail("expected terminal loadFailed readiness, got \(session.qualifiedRestorationReadiness)")
            }
            XCTAssertNotEqual(session.operationAdmissionFailureMessage, AgentTabSession.loadingAdmissionFailureMessage)
            XCTAssertNil(fixture.viewModel.makeComposerSubmitTarget(tabID: fixture.tabID, session: session))
            XCTAssertEqual(
                fixture.viewModel.composerSubmitDisabledReason(tabID: fixture.tabID, session: session),
                session.operationAdmissionFailureMessage
            )
            guard case let .unavailable(.loadFailed, retry?) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("expected loadFailed pane presentation, got \(fixture.viewModel.ui.transcript.snapshot.panePresentation)")
            }

            let ensured = await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID)
            XCTAssertTrue(ensured === session)
            XCTAssertNotEqual(ensured.operationAdmissionFailureMessage, AgentTabSession.loadingAdmissionFailureMessage)

            // Clearing the conflict lets explicit Retry restore normally.
            competingScope.replaceSessions([:])
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date()),
                for: workspace
            )
            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .started)
            await fixture.gate.waitUntilEntered()
            let retryTask = try XCTUnwrap(session.persistedLoadTask)
            await fixture.gate.open()
            await retryTask.value
            XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
            fixture.viewModel.applySessionToBindings(session)
            XCTAssertEqual(fixture.viewModel.ui.transcript.snapshot.panePresentation, .welcome)
        }
    }

    func testAutomaticAttemptCaptureWithUnscopedBindingSettlesReadinessAndPresentation() async throws {
        try await withSavedSelectedTab { fixture in
            let originalWorkspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            let duplicateWorkspace = WorkspaceModel(
                name: "Duplicate",
                repoPaths: [],
                ephemeralFlag: true,
                composeTabs: [ComposeTabState(id: fixture.tabID, name: "Duplicate", activeAgentSessionID: fixture.sessionID)],
                activeComposeTabID: fixture.tabID
            )
            fixture.manager.workspaces = [originalWorkspace, duplicateWorkspace]

            let session = fixture.viewModel.session(for: fixture.tabID)
            XCTAssertNil(session.persistentSessionBindingIdentity?.workspaceID, "precondition: unscoped runtimeOnly binding")
            guard case .pending = session.qualifiedRestorationReadiness else {
                return XCTFail("precondition: pending readiness")
            }

            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            guard case .terminal(_, .loadFailed) = session.qualifiedRestorationReadiness else {
                return XCTFail("expected terminal loadFailed, got \(session.qualifiedRestorationReadiness)")
            }
            XCTAssertNotEqual(session.operationAdmissionFailureMessage, AgentTabSession.loadingAdmissionFailureMessage)
            XCTAssertEqual(
                fixture.viewModel.composerSubmitDisabledReason(tabID: fixture.tabID, session: session),
                session.operationAdmissionFailureMessage
            )
            guard case .unavailable(.loadFailed, _) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("expected loadFailed pane presentation, got \(fixture.viewModel.ui.transcript.snapshot.panePresentation)")
            }
        }
    }

    func testExplicitRetryAttemptCaptureFailureSettlesReadinessConsistently() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            guard case let .unavailable(.interrupted, retry?) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("precondition: interrupted with Retry")
            }

            let competingScope = AgentSessionRuntimeStore.shared.makeScope()
            let competingSession = competingScope.makeSession(tabID: UUID())
            competingSession.installPersistentSessionBinding(
                .init(tabID: competingSession.tabID, sessionID: fixture.sessionID, workspaceID: workspace.id)
            )
            competingScope.replaceSessions([competingSession.tabID: competingSession])
            defer { competingScope.replaceSessions([:]) }

            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .started)
            try await AsyncTestWait.waitUntil("explicit retry settles when Attempt.capture returns nil") {
                await MainActor.run {
                    guard case .settled(_, .cancelled)? = fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.phase else {
                        return false
                    }
                    return true
                }
            }
            XCTAssertTrue(session.qualifiedRestorationReadiness.isInterrupted)
            XCTAssertNil(session.qualifiedRestorationReadiness.terminalFailure)
            XCTAssertFalse(session.hasLoadedPersistedState)
            XCTAssertNotEqual(session.operationAdmissionFailureMessage, AgentTabSession.loadingAdmissionFailureMessage)
            guard case .unavailable(.interrupted, _) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("expected interrupted pane presentation, got \(fixture.viewModel.ui.transcript.snapshot.panePresentation)")
            }
        }
    }

    func testPerformPersistedSessionLoadObsoleteConflictSettlesAndSupersededPreservesSuccessor() async throws {
        // Conflicting writer making Attempt.ownsBinding false without a successor settles out of pending/loading.
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)

            let competingScope = AgentSessionRuntimeStore.shared.makeScope()
            let competingSession = competingScope.makeSession(tabID: UUID())
            competingSession.installPersistentSessionBinding(
                .init(tabID: competingSession.tabID, sessionID: fixture.sessionID, workspaceID: workspace.id)
            )
            competingScope.replaceSessions([competingSession.tabID: competingSession])
            defer { competingScope.replaceSessions([:]) }

            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            guard case .terminal(_, .loadFailed) = session.qualifiedRestorationReadiness else {
                return XCTFail("expected terminal loadFailed on obsolete non-reacquired exit, got \(session.qualifiedRestorationReadiness)")
            }
            XCTAssertTrue(session.hasLoadedPersistedState)
            guard case .unavailable(.loadFailed, _) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("expected loadFailed pane presentation, got \(fixture.viewModel.ui.transcript.snapshot.panePresentation)")
            }
        }

        // Genuinely superseded by a newer binding exits quietly without disturbing the successor.
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            let dataService = AgentSessionDataService.shared
            let replacementID = UUID()
            _ = try await dataService.saveAgentSession(
                AgentSession(id: replacementID, name: "Replacement", savedAt: Date()),
                for: workspace
            )
            let originalID = fixture.sessionID
            let gate = fixture.gate
            await dataService.test_setAfterHydrationPrepareHook { preparedSessionID in
                guard preparedSessionID == originalID || preparedSessionID == replacementID else { return }
                try await gate.hold()
            }

            fixture.viewModel.setAgentModeActive(true)
            await gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let oldTask = try XCTUnwrap(session.persistedLoadTask)

            let replacementBinding = try XCTUnwrap(fixture.viewModel.test_installPersistentSessionBinding(
                sessionID: replacementID,
                on: session,
                updateWorkspaceMetadata: true
            ))
            // Let the old preparation unwind while any legitimate successor remains held.
            await gate.releaseNext()
            await oldTask.value

            XCTAssertEqual(session.activeAgentSessionID, replacementID)
            XCTAssertFalse(session.hasLoadedPersistedState)
            guard case .pending = session.qualifiedRestorationReadiness else {
                return XCTFail("old task must not settle successor readiness, got \(session.qualifiedRestorationReadiness)")
            }

            await gate.open()
            let ensured = await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID)
            XCTAssertEqual(ensured.persistentSessionBindingIdentity, replacementBinding)
            XCTAssertTrue(ensured.qualifiedRestorationReadiness.isAuthoritative)
        }
    }

    func testPerformPersistedSessionLoadWorkspaceMismatchSettlesOutOfPending() async throws {
        try await withSavedSelectedTab { fixture in
            let otherWorkspace = WorkspaceModel(name: "Other", repoPaths: [], ephemeralFlag: true)
            fixture.manager.workspaces.append(otherWorkspace)
            let session = fixture.viewModel.session(for: fixture.tabID)

            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            // Active workspace changes after onTabChanged schedules loadSessionFromDisk.
            fixture.manager.activeWorkspace = otherWorkspace
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertTrue(session.hasLoadedPersistedState)
            guard case .terminal(_, .loadFailed) = session.qualifiedRestorationReadiness else {
                return XCTFail("expected terminal loadFailed on workspace mismatch, got \(session.qualifiedRestorationReadiness)")
            }
            XCTAssertNotEqual(session.operationAdmissionFailureMessage, AgentTabSession.loadingAdmissionFailureMessage)
            if case .loading? = fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.phase {
                XCTFail("The workspace mismatch left the transcript load pending")
            }
        }
    }

    func testPostCancelledLoadMCPAndComposerAdmissionReportsInterruptedWithRetry() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(id: fixture.sessionID, name: "Saved", savedAt: Date()),
                for: workspace
            )
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)

            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            XCTAssertTrue(session.qualifiedRestorationReadiness.isInterrupted)
            XCTAssertNil(session.qualifiedRestorationReadiness.terminalFailure)
            XCTAssertFalse(session.hasLoadedPersistedState)

            let expectedError = try XCTUnwrap(session.operationAdmissionFailureMessage)
            XCTAssertNotEqual(expectedError, AgentTabSession.loadingAdmissionFailureMessage)
            XCTAssertTrue(expectedError.localizedCaseInsensitiveContains("interrupted"))
            XCTAssertTrue(expectedError.localizedCaseInsensitiveContains("retry"))
            XCTAssertEqual(
                fixture.viewModel.composerSubmitDisabledReason(tabID: fixture.tabID, session: session),
                expectedError
            )

            // Automatic ensureSessionReady skips reloading a cancelled outcome and keeps the interrupted error.
            let readySession = await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID)
            XCTAssertTrue(readySession === session)
            let gateEntries = await fixture.gate.entries
            XCTAssertEqual(gateEntries, 1, "automatic ensureSessionReady must not reload cancelled outcome")
            XCTAssertEqual(readySession.operationAdmissionFailureMessage, expectedError)

            do {
                _ = try await fixture.viewModel.mcpPreflightResidentActivation(sessionID: fixture.sessionID)
                XCTFail("Expected interrupted restoration error from mcpPreflightResidentActivation")
            } catch let error as MCPError {
                guard case let .invalidParams(message) = error else {
                    return XCTFail("Expected invalidParams, got \(error)")
                }
                XCTAssertEqual(message, expectedError)
            }

            do {
                _ = try await fixture.viewModel.mcpActivateControlContext(
                    forTabID: fixture.tabID,
                    sessionID: fixture.sessionID,
                    originatingConnectionID: UUID()
                )
                XCTFail("Expected interrupted restoration error from mcpActivateControlContext")
            } catch let error as MCPError {
                guard case let .invalidParams(message) = error else {
                    return XCTFail("Expected invalidParams, got \(error)")
                }
                XCTAssertEqual(message, expectedError)
            }

            // Explicit UI Retry clears the interrupted state and restores authoritative readiness.
            guard case let .unavailable(.interrupted, retry?) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("precondition: interrupted with Retry")
            }
            await fixture.gate.rearm()
            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .started)
            await fixture.gate.waitUntilEntered(count: 2)
            await fixture.gate.open()
            await session.persistedLoadTask?.value
            XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
            XCTAssertNil(session.operationAdmissionFailureMessage)
        }
    }

    func testObsoleteReadDoesNotSettleReacquiredIncarnationWhenCompetingScopeExists() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)

            // Reacquire a fresh writer incarnation on the same session object while another scope
            // claims the same sessionID so `Attempt.capture` cannot distinguish the old incarnation.
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            let scope = fixture.viewModel.runtimeSessionStore
            let previousSessions = scope.sessions
            scope.replaceSessions([:])
            scope.replaceSessions(previousSessions)

            let competingScope = AgentSessionRuntimeStore.shared.makeScope()
            let competingSession = competingScope.makeSession(tabID: UUID())
            competingSession.installPersistentSessionBinding(
                .init(tabID: competingSession.tabID, sessionID: fixture.sessionID, workspaceID: workspace.id)
            )
            competingScope.replaceSessions([competingSession.tabID: competingSession])
            defer { competingScope.replaceSessions([:]) }

            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)

            guard case .pending = session.qualifiedRestorationReadiness else {
                return XCTFail("expected obsolete read to leave reacquired incarnation pending, got \(session.qualifiedRestorationReadiness)")
            }
            XCTAssertFalse(session.hasLoadedPersistedState)
        }
    }

    func testInterruptedWriterWithoutPresentationReceiptWaitsForExplicitRetry() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            let saved = AgentSession(
                id: fixture.sessionID, name: "Saved", savedAt: Date(),
                items: [AgentChatItemPersist(from: AgentChatItem(kind: .user, text: "Saved transcript"))]
            )
            _ = try await AgentSessionDataService.shared.saveAgentSession(saved, for: workspace)
            let session = fixture.viewModel.session(for: fixture.tabID)
            session.recordRestorationInterrupted()
            XCTAssertTrue(session.qualifiedRestorationReadiness.isInterrupted)
            XCTAssertNil(fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.attempt)
            await fixture.gate.open()

            let ensured = await fixture.viewModel.ensureSessionReady(tabID: fixture.tabID)
            XCTAssertTrue(ensured === session)
            XCTAssertTrue(ensured.qualifiedRestorationReadiness.isInterrupted)
            let automaticReads = await fixture.gate.entries
            XCTAssertEqual(automaticReads, 0)

            let restored = await fixture.viewModel.retrySessionRestoration(tabID: fixture.tabID, expectedSession: session)
            XCTAssertTrue(restored)
            XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
            XCTAssertEqual(session.items.map(\.text), ["Saved transcript"])
            let explicitReads = await fixture.gate.entries
            XCTAssertEqual(explicitReads, 1)
        }
    }

    func testCurrentRestorationProofSurvivesOlderPresenterRead() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)

            // A concurrent saved-target preparation committed this writer while the pane was reading.
            session.setItemsSilently([.init(kind: .user, text: "Prepared transcript")], reason: .persistedSessionHydration)
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.hasLoadedPersistedState = true

            await fixture.gate.open()
            await loadTask.value
            XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
            XCTAssertEqual(session.items.map(\.text), ["Prepared transcript"])
            guard case .settled(_, .payloadApplied)? = fixture.viewModel.transcriptRestoration.record(for: fixture.tabID)?.phase else {
                return XCTFail("Expected the pane to settle using the current restoration proof")
            }
        }
    }

    func testRetrySessionRestorationRecoversInterruptedAndInterruptedRetryResetsPendingWithoutDisturbingRetiring() async throws {
        try await withSavedSelectedTab { fixture in
            let workspace = try XCTUnwrap(fixture.manager.activeWorkspace)
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                AgentSession(
                    id: fixture.sessionID,
                    name: "Saved",
                    savedAt: Date(),
                    items: [AgentChatItemPersist(from: AgentChatItem(kind: .user, text: "Saved prompt"))]
                ),
                for: workspace
            )
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let firstLoad = try XCTUnwrap(session.persistedLoadTask)

            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await firstLoad.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            XCTAssertTrue(session.qualifiedRestorationReadiness.isInterrupted)

            // UI Retry resets `.interrupted` -> `.pending` immediately when admitted.
            guard case let .unavailable(.interrupted, retry?) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("precondition: interrupted pane with Retry")
            }
            await fixture.gate.rearm()
            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .started)
            guard case .pending = session.qualifiedRestorationReadiness else {
                return XCTFail("expected retryTranscriptRestoration to reset interrupted -> pending, got \(session.qualifiedRestorationReadiness)")
            }
            await fixture.gate.waitUntilEntered(count: 2)

            // Cancelling the retry transitions `.pending` -> `.interrupted`.
            let retryLoad = try XCTUnwrap(session.persistedLoadTask)
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await retryLoad.value
            XCTAssertTrue(session.qualifiedRestorationReadiness.isInterrupted)

            // Non-empty cancelled local drift makes transcript retry non-retryable, while
            // `retrySessionRestoration` (from the recovery view) still restores authority.
            guard case let .unavailable(.interrupted, interruptedRetry?) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("precondition: interrupted pane before local drift")
            }
            session.appendItem(AgentChatItem(kind: .user, text: "Local drift"))
            XCTAssertFalse(session.items.isEmpty)
            XCTAssertTrue(session.qualifiedRestorationReadiness.isInterrupted)
            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(interruptedRetry), .notRetryable)

            await fixture.gate.rearm()
            let recoveryTask = Task {
                await fixture.viewModel.retrySessionRestoration(tabID: fixture.tabID, expectedSession: session)
            }
            await fixture.gate.waitUntilEntered(count: 3)
            await fixture.gate.open()
            let recovered = await recoveryTask.value
            XCTAssertTrue(recovered)
            XCTAssertTrue(session.qualifiedRestorationReadiness.isAuthoritative)
            XCTAssertEqual(session.items.map(\.text), ["Saved prompt"])
        }
    }

    func testRetiringScopePreventsUnstartedRetryFromRecordingInterrupted() async throws {
        try await withSavedSelectedTab { fixture in
            fixture.viewModel.setAgentModeActive(true)
            let activationGeneration = fixture.viewModel.test_sessionActivationGeneration
            await fixture.gate.waitUntilEntered()
            let session = try XCTUnwrap(fixture.viewModel.sessions[fixture.tabID])
            let loadTask = try XCTUnwrap(session.persistedLoadTask)
            fixture.viewModel.cancelPersistedLoad(for: session)
            await fixture.gate.open()
            await loadTask.value
            await fixture.completions.wait(tabID: fixture.tabID, generation: activationGeneration)
            guard case let .unavailable(.interrupted, retry?) = fixture.viewModel.ui.transcript.snapshot.panePresentation else {
                return XCTFail("precondition: interrupted pane with Retry")
            }

            await fixture.gate.rearm()
            XCTAssertEqual(fixture.viewModel.retryTranscriptRestoration(retry), .started)
            // Retire the host before the retry Task runs `loadSessionFromDisk`.
            fixture.viewModel.runtimeHost.beginRetirement().startIfNeeded()
            await fixture.gate.open()
            await Task.yield()
            await Task.yield()

            XCTAssertFalse(
                session.qualifiedRestorationReadiness.isInterrupted,
                "retiring scope must not settle an unstarted retry to interrupted"
            )
        }
    }
}

final class AgentReadableActivityPresentationTests: XCTestCase {
    private func linkedMessages(terminal: Bool = false) -> [AgentChatItem] {
        let workspace = UUID()
        let links = [UUID(), UUID()].map { id in
            AgentSessionDeepLinkRoute(workspaceID: workspace, tabID: UUID(), sessionID: id).url
        }
        let body = "**Review both results**\n\n" + String(repeating: "Sample context. ", count: 24)
            + "\n\n[First](\(links[0])) and [Second](\(links[1]))\n\nEnd of message."
        var items: [AgentChatItem] = [.user("Compare", sequenceIndex: 0), .assistant("Initial response", sequenceIndex: 1)]
        func addTool(_ name: String) {
            let id = UUID()
            items.append(.toolCall(name: name, invocationID: id, argsJSON: "{}", sequenceIndex: items.count))
            items.append(.toolResult(name: name, invocationID: id, resultJSON: "{}", isError: false, sequenceIndex: items.count))
        }
        for name in ["read_file", "Edit", "Bash"] {
            for _ in 0 ..< 3 {
                addTool(name)
            }
        }
        if !terminal { items.append(.assistant(body, sequenceIndex: items.count)) }
        // Keep the linked message just outside the 24 detailed tool executions.
        for _ in 0 ..< 24 {
            addTool("agent_session_link")
        }
        if terminal {
            items.append(.assistant(body, sequenceIndex: items.count))
        } else {
            addTool("read_file")
        }
        return items
    }

    private func localProjection(_ transcript: AgentTranscript, cold: Bool) -> AgentTranscriptProjection {
        AgentSessionTranscriptBuilder.buildTranscriptPresentation(
            from: transcript, sourceItems: AgentTranscriptIO.workingSourceItems(from: transcript),
            selectedAgent: .codexExec, previousPerformanceSnapshot: .empty,
            isCompressedHistoryRevealed: true, isColdLoad: cold
        ).projection
    }

    private func assertLinkedRows(_ rows: [AgentChatItem], expected: [AgentChatItem], file: StaticString = #filePath, line: UInt = #line) throws {
        let messages = rows.filter { $0.kind == .assistant || $0.kind == .assistantInline }
        XCTAssertEqual(messages.map(\.id), expected.map(\.id), file: file, line: line)
        for source in expected {
            let row = try XCTUnwrap(messages.first { $0.id == source.id }, file: file, line: line)
            XCTAssertTrue(row.text.utf8.elementsEqual(source.text.utf8), "Markdown copy source changed", file: file, line: line)
        }
        let linked = try XCTUnwrap(messages.last, file: file, line: line)
        let parsed = try AttributedString(markdown: linked.text)
        let ids = parsed.runs.compactMap { run -> UUID? in
            guard let url = run.link, case let .route(.agentSession(route)) = AppDeepLinkRoute.parse(url: url) else { return nil }
            return route.sessionID
        }
        XCTAssertEqual(Set(ids).count, 2, file: file, line: line)
    }

    func testReadableActivityColdRetainsPublicMessageWithoutToolDetails() throws {
        let items = linkedMessages()
        let input = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed)
        let saved = AgentTranscriptPolicyPipeline.persistedTranscript(from: input).transcript
        let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(restored.turns.first?.retentionTier, .full)
        let expected = items.filter { $0.kind == .assistant }
        let warm = localProjection(restored, cold: false).workingBlocks
        let actionable = try XCTUnwrap(warm.first { $0.kind == .groupedHistory && !$0.rows.isEmpty })
        XCTAssertTrue(actionable.supportsActivityExpansion)
        XCTAssertEqual(actionable.defaultPresentation, .collapsed)
        XCTAssertFalse(actionable.showsInlineAssistantRows(liveTurnID: nil, isExpanded: false))
        let expanded = warm.flatMap { block in
            block.groupedHistory?.sections.flatMap(\.childBlocks).flatMap(\.rows) ?? block.rows
        }
        try assertLinkedRows(expanded, expected: expected)
        let cold = localProjection(restored, cold: true).workingBlocks
        let degraded = try XCTUnwrap(cold.first { $0.id == actionable.id })
        XCTAssertFalse(degraded.supportsActivityExpansion)
        XCTAssertTrue(degraded.showsInlineAssistantRows(liveTurnID: nil, isExpanded: false))
        XCTAssertEqual(degraded.primaryAnchor, actionable.primaryAnchor)
        let groups = cold.compactMap(\.groupedHistory)
        XCTAssertFalse(groups.isEmpty)
        XCTAssertTrue(groups.allSatisfy(\.sections.isEmpty))
        XCTAssertTrue(cold.filter { $0.kind == .groupedHistory }.flatMap(\.rows).allSatisfy { $0.kind == .assistant || $0.kind == .assistantInline })
        try assertLinkedRows(cold.flatMap(\.rows), expected: expected)
    }

    func testLiveAssistantRowsStayVisibleWithoutDuplicationWhileToolsCanExpand() throws {
        let items = linkedMessages()
        let input = AgentTranscriptIO.buildTranscript(from: items, terminalState: .running)
        let turn = try XCTUnwrap(input.turns.last)
        XCTAssertFalse(turn.isCompleted)
        let projection = localProjection(input, cold: false)
        let blocks = projection.workingBlocks
        XCTAssertTrue(blocks.contains { $0.turnID == turn.id && $0.kind == .groupedHistory })
        let group = try XCTUnwrap(blocks.first { $0.kind == .groupedHistory && !$0.rows.isEmpty })
        XCTAssertTrue(group.supportsActivityExpansion)
        XCTAssertTrue(group.showsInlineAssistantRows(liveTurnID: turn.id, isExpanded: false))
        XCTAssertFalse(group.showsInlineAssistantRows(liveTurnID: turn.id, isExpanded: true))
        XCTAssertFalse(group.showsInlineAssistantRows(liveTurnID: nil, isExpanded: false))
        XCTAssertTrue(group.showsInlineAssistantRows(liveTurnID: nil, isExpanded: false, toolsOnly: true))
        XCTAssertFalse(group.showsInlineAssistantRows(liveTurnID: nil, isExpanded: true, toolsOnly: true))
        try assertLinkedRows(blocks.flatMap(\.rows), expected: items.filter { $0.kind == .assistant })
    }

    func testReadableActivityArchivedConclusionUsesRetainedBodyLocally() throws {
        let items = linkedMessages(terminal: true)
        let answer = try XCTUnwrap(items.last)
        var input = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed, compact: false)
        input.turns[0].retentionTier = .archived
        let saved = AgentTranscriptPolicyPipeline.persistedTranscript(from: input).transcript
        let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(restored.allActivities.first { $0.id == answer.id }?.text, answer.text)
        let historical = AgentTranscriptProjectionBuilder.build(from: restored)
        XCTAssertNotEqual(historical.archivedRows.first { $0.id == answer.id }?.text, answer.text)
        let local = localProjection(restored, cold: true)
        try assertLinkedRows(local.archivedBlocks.flatMap(\.rows), expected: [answer])
        XCTAssertEqual(AgentTranscriptProjectionBuilder.build(from: restored), historical)
    }

    func testReadableActivityColdExcludesPrivateFields() {
        let request = AgentChatItem.user("Compare", sequenceIndex: 0)
        let answer = AgentChatItem.assistant("Public body", sequenceIndex: 1)
        var source = AgentTranscriptIO.buildTranscript(
            from: [request, answer, .thinking("Private thought", sequenceIndex: 2)],
            terminalState: .completed, compact: false
        )
        source.turns[0].responseSpans[0].activities[0].reasoning = "Private reasoning"
        source.turns[0].responseSpans[0].activities[0].attachments = [.init(source: .url("https://example.invalid/private"))]
        let blocks = localProjection(source, cold: true).workingBlocks
        let rows = blocks.flatMap(\.rows).filter { $0.kind == .assistant || $0.kind == .assistantInline }
        XCTAssertEqual(rows.map(\.text), [answer.text])
    }

    func testReadableActivityLegacyPreviewHasNoInventedReply() throws {
        var input = AgentTranscriptIO.buildTranscript(from: linkedMessages(), terminalState: .completed, compact: false)
        input.turns[0].retentionTier = .summary
        input.turns[0].responseSpans[0].activities = []
        input.turns[0].responseSpans[0].collapsedSummary = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: 17, hiddenAssistantCount: 3, hiddenProgressCount: 0, hiddenNoteCount: 0,
            toolSummary: .init(
                toolCount: 17,
                toolNames: ["Bash"],
                keyPaths: [],
                containsRunningWork: false,
                containsFailure: false,
                containsWarning: true,
                shortNarration: "**Review both results**…"
            )
        )
        let decoded = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(input))
        let blocks = localProjection(decoded, cold: true).workingBlocks
        let history = try XCTUnwrap(blocks.compactMap(\.groupedHistory).first)
        XCTAssertEqual(history.summary.hiddenToolCardCount, 17)
        XCTAssertEqual(history.summary.toolSummary?.shortNarration, "**Review both results**…")
        XCTAssertTrue(history.sections.isEmpty)
        XCTAssertFalse(blocks.contains { $0.supportsActivityExpansion || $0.showsInlineAssistantRows(liveTurnID: nil, isExpanded: false) })
        XCTAssertFalse(blocks.contains { $0.kind == .conclusion || $0.kind == .standaloneAssistant })
    }

    func testReadableActivityLocalFallbackUsesOnlyPublicFields() throws {
        let items = linkedMessages()
        let linked = try XCTUnwrap(items.last { $0.kind == .assistant })
        var input = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed)
        let index = try XCTUnwrap(input.turns[0].responseSpans[0].activities.firstIndex { $0.id == linked.id })
        input.turns[0].responseSpans[0].activities[index].reasoning = "private"
        input.turns[0].responseSpans[0].activities[index].attachments = [.init(source: .url("https://example.invalid/private"))]
        let compacted = AgentTranscriptCompactor.compact(input)
        let historical = AgentTranscriptProjectionBuilder.build(from: compacted)
        XCTAssertTrue(historical.workingBlocks.filter { $0.kind == .groupedHistory }.allSatisfy(\.rows.isEmpty))
        let local = localProjection(compacted, cold: true)
        let fallback = local.workingBlocks.filter { $0.showsInlineAssistantRows(liveTurnID: nil, isExpanded: false) }.flatMap(\.rows)
        XCTAssertEqual(fallback.map(\.id), [linked.id])
        let row = try XCTUnwrap(fallback.first)
        XCTAssertEqual(row.text, linked.text)
        XCTAssertNil(row.reasoning)
        XCTAssertTrue(row.attachments.isEmpty)
        XCTAssertNil(row.toolResultJSON)
        XCTAssertFalse(local.workingRows.contains { $0.id == linked.id })
    }

    func testReadableActivityLargeHistoryPreservesProjectionBudgetAndReuse() {
        var items: [AgentChatItem] = []
        for _ in 0 ..< 50 {
            for var item in linkedMessages() {
                item.sequenceIndex = items.count
                items.append(item)
            }
        }
        let input = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed, compact: false)
        let baseline = AgentTranscriptProjectionBuilder.buildWithCaches(from: input, turnCaches: [:], replyPresentation: true).projection
        let first = AgentTranscriptProjectionBuilder.buildWithCaches(from: input, turnCaches: [:], replyPresentation: true)
        XCTAssertEqual(first.projection.workingUnitCount, baseline.workingUnitCount)
        XCTAssertEqual(first.projection.workingBlocks.map(\.id), baseline.workingBlocks.map(\.id))
        XCTAssertEqual(first.projection.workingRows.map(\.id), baseline.workingRows.map(\.id))
        XCTAssertEqual(first.projection.anchorBlockIndex, baseline.anchorBlockIndex)
        let messages = first.projection.workingBlocks.flatMap(\.rows).filter { $0.kind == .assistant }
        XCTAssertEqual(messages.map(\.id), items.filter { $0.kind == .assistant }.map(\.id))
        var classified: [UUID] = []
        let warm = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: input, turnCaches: first.updatedTurnCaches, replyPresentation: true,
            onReplyClassification: { classified.append($0) }
        )
        XCTAssertTrue(classified.isEmpty)
        XCTAssertEqual(first.projection, warm.projection)
    }
}
