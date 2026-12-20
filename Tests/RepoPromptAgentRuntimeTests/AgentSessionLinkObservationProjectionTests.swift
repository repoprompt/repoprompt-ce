import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionLinkObservationProjectionTests: XCTestCase {
    func testSendBlockersSortDeterministicallyAndClearWhenReady() {
        let ready = AgentSessionLinkSendReadinessInputs(
            status: .idle,
            runStateIsActive: false,
            hasLoadedPersistedState: true,
            bindingTransitionInProgress: false,
            terminalCommitInProgress: false,
            mcpFollowUpRunPending: false,
            isComposerSubmissionInFlight: false,
            isPreparingInitialWorktree: false,
            isChangingExecutionLocation: false,
            hasPendingInstructions: false,
            hasPendingACPSteeringInstructions: false,
            hasPendingClaudeSteeringInstructions: false,
            hasPendingAutoWake: false,
            hasPendingSelfCompact: false,
            stopInProgress: false,
            backgroundCompactionSettling: false,
            isCandidateClosing: false,
            subscriptionAccountReadOnly: false,
            providerSwitchUnconfirmed: false,
            providerHandoverNeedsReview: false
        )
        XCTAssertTrue(AgentSessionLinkObservationProjection.sendBlockers(ready).isEmpty)

        var blocked = ready
        blocked.status = .running
        blocked.backgroundCompactionSettling = true
        blocked.providerSwitchUnconfirmed = true
        XCTAssertEqual(
            AgentSessionLinkObservationProjection.sendBlockers(blocked),
            [.backgroundCompactionSettling, .providerSwitchUnconfirmed, .statusNotIdle]
        )
    }

    func testLaneFailureReasonMapsOnlyCancelledAndStampedFailedStates() {
        XCTAssertEqual(
            AgentSessionLinkObservationProjection.laneFailureReason(for: .cancelled, stamped: nil),
            .cancelled
        )
        XCTAssertEqual(
            AgentSessionLinkObservationProjection.laneFailureReason(for: .failed, stamped: .timeout),
            .timeout
        )
        XCTAssertNil(AgentSessionLinkObservationProjection.laneFailureReason(for: .failed, stamped: nil))
        XCTAssertNil(AgentSessionLinkObservationProjection.laneFailureReason(for: .completed, stamped: .agentError))
    }

    func testUnavailableSnapshotFailsClosedWithSessionUnavailableBlocker() {
        let candidate = AgentSessionLinkEndpointCandidate(
            windowID: 1,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 0,
            isTopLevel: true,
            hasLoadedPersistedState: true,
            bindingTransitionInProgress: false,
            isClosing: false,
            isMCPControlled: false,
            isMCPOriginated: false,
            roleAllowsOutboundMonitoring: true,
            displayName: "Worker",
            providerDisplayName: "Codex",
            locationLabel: nil
        )
        let snapshot = AgentSessionLinkObservationProjection.unavailableSnapshot(for: candidate)
        XCTAssertEqual(snapshot.sessionID, candidate.sessionID)
        XCTAssertFalse(snapshot.idleForSend)
        XCTAssertEqual(snapshot.board.sendBlockers, [AgentSessionLinkSendBlocker.sessionUnavailable.rawValue])
    }

    func testToolPolicyMapsTaskLabelsToCanonicalRoles() {
        XCTAssertEqual(AgentSessionLinkToolPolicy.role(for: .explore), .explore)
        XCTAssertEqual(AgentSessionLinkToolPolicy.role(for: .engineer), .engineer)
        XCTAssertEqual(AgentSessionLinkToolPolicy.role(for: .pair), .engineer)
        XCTAssertEqual(AgentSessionLinkToolPolicy.role(for: .design), .engineer)
        XCTAssertEqual(AgentSessionLinkToolPolicy.role(for: nil), .direct)
        XCTAssertTrue(AgentSessionLinkToolPolicy.allowsOutboundMonitoring(taskLabelKind: nil))
        XCTAssertFalse(AgentSessionLinkToolPolicy.allowsOutboundMonitoring(taskLabelKind: .explore))
    }

    @MainActor
    func testOverseerMessageExclusionReflectsCodexComputerUseState() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        XCTAssertFalse(session.isExcludedFromOverseerMessages)

        session.pendingCodexComputerUseActivation = CodexComputerUseActivation(id: UUID(), createdAt: Date())
        XCTAssertTrue(session.isExcludedFromOverseerMessages)

        session.pendingCodexComputerUseActivation = nil
        session.codexComputerUseArmingRequestID = UUID()
        XCTAssertTrue(session.isExcludedFromOverseerMessages)

        session.codexComputerUseArmingRequestID = nil
        session.codexControllerFeatureState = AgentTabSession.CodexControllerFeatureState(
            computerUseEnabled: true,
            goalSupportEnabled: false,
            reasoningSummariesEnabled: false,
            memoriesEnabled: false
        )
        XCTAssertTrue(session.isExcludedFromOverseerMessages)
    }

    @MainActor
    func testObservationSnapshotReflectsLoadedIdleAndClosingSessionState() {
        let tabID = UUID()
        let session = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
        session.hasLoadedPersistedState = true
        session.runState = .completed

        let candidate = AgentSessionLinkEndpointCandidate(
            windowID: 1,
            workspaceID: UUID(),
            tabID: tabID,
            sessionID: UUID(),
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 0,
            isTopLevel: true,
            hasLoadedPersistedState: true,
            bindingTransitionInProgress: false,
            isClosing: false,
            isMCPControlled: false,
            isMCPOriginated: false,
            roleAllowsOutboundMonitoring: true,
            displayName: "Worker",
            providerDisplayName: "Codex",
            locationLabel: nil
        )

        let ready = AgentSessionLinkObservationProjection.observationSnapshot(
            for: session,
            candidate: candidate,
            subagentCounts: (running: 1, finished: 2)
        )
        XCTAssertEqual(ready.status, .idle)
        XCTAssertTrue(ready.idleForSend)
        XCTAssertTrue(ready.board.sendBlockers.isEmpty)
        XCTAssertEqual(ready.board.runOutcome, .completed)
        XCTAssertEqual(ready.board.subagentRunning, 1)
        XCTAssertEqual(ready.board.subagentFinished, 2)
        XCTAssertTrue(ready.board.subagentCountsKnown)

        let closingCandidate = AgentSessionLinkEndpointCandidate(
            windowID: 1,
            workspaceID: candidate.workspaceID,
            tabID: tabID,
            sessionID: candidate.sessionID,
            persistentBindingGeneration: candidate.persistentBindingGeneration,
            bindingTransitionGeneration: 0,
            isTopLevel: true,
            hasLoadedPersistedState: true,
            bindingTransitionInProgress: false,
            isClosing: true,
            isMCPControlled: false,
            isMCPOriginated: false,
            roleAllowsOutboundMonitoring: true,
            displayName: "Worker",
            providerDisplayName: "Codex",
            locationLabel: nil
        )
        let closing = AgentSessionLinkObservationProjection.observationSnapshot(
            for: session,
            candidate: closingCandidate,
            subagentCounts: nil
        )
        XCTAssertFalse(closing.idleForSend)
        XCTAssertEqual(closing.board.sendBlockers, [AgentSessionLinkSendBlocker.candidateClosing.rawValue])
        XCTAssertFalse(closing.board.subagentCountsKnown)
    }

    @MainActor
    func testSupplementalNeedsUserFailsClosedWhenSessionDoesNotPermitBoundOperations() {
        let tabID = UUID()
        let session = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
        let binding = AgentPersistentSessionBindingIdentity(
            tabID: tabID,
            sessionID: UUID(),
            generation: UUID(),
            workspaceID: UUID()
        )
        let token = AgentSessionRestorationBindingToken(
            bindingIdentity: binding,
            bindingTransitionGeneration: 0
        )
        session.bindingRestoration.persistentSessionBindingIdentity = binding
        session.bindingRestoration.restorationReadiness = .pending(token)
        XCTAssertNil(AgentSessionLinkObservationProjection.supplementalNeedsUser(for: session))
    }

    @MainActor
    func testSupplementalNeedsUserRequiresTheCurrentBindingEvenAfterSameSessionRestoration() {
        let tabID = UUID(), sessionID = UUID(), workspaceID = UUID()
        let session = AgentTabSession(tabID: tabID, reconcileContextWindow: { _ in })
        func restore() {
            session.installPersistentSessionBinding(.init(
                tabID: tabID, sessionID: sessionID, generation: UUID(), workspaceID: workspaceID
            ))
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            XCTAssertTrue(session.permitsBoundOperationAndSave)
        }
        restore()
        session.installRunID(UUID())
        let owner = session.beginRunAttempt(source: "hook review")
        XCTAssertTrue(session.isCurrentRunAttemptForCurrentBinding(owner))
        XCTAssertEqual(AgentSessionLinkObservationProjection.supplementalNeedsUser(for: session), false)
        session.pendingCodexHookReview = AgentCodexHookReviewRequest(
            tabID: tabID, runAttemptID: owner.attemptID, runID: session.runID, executionCWD: "/tmp",
            hooks: [], phase: .reviewRequired, gateGeneration: 1
        )
        XCTAssertEqual(AgentSessionLinkObservationProjection.supplementalNeedsUser(for: session), true)

        let generation = session.beginPersistentBindingTransition()
        XCTAssertNil(AgentSessionLinkObservationProjection.supplementalNeedsUser(for: session))
        restore()
        session.finishPersistentBindingTransition(generation: generation)
        XCTAssertEqual(session.activeRunOwnership, owner)
        XCTAssertFalse(session.isCurrentRunAttemptForCurrentBinding(owner))
        XCTAssertNil(AgentSessionLinkObservationProjection.supplementalNeedsUser(for: session))
        session.pendingCodexHookReview = nil
        XCTAssertNil(AgentSessionLinkObservationProjection.supplementalNeedsUser(for: session))
    }
}
