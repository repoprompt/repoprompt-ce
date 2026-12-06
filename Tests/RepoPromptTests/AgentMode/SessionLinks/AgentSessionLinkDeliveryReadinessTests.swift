import Foundation
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Truth table for the pure send-admission reducer.
///
/// `send` is the only oversight operation that mutates a target, so its blocker matrix is the
/// feature's security contract. Driving it as a value function is deliberate: proving the matrix by
/// steering a live `AgentModeViewModel` through every run/wait/interaction/queue/transition
/// combination would be untestable in practice, and a missed combination is a delivery into a busy
/// session.
final class AgentSessionLinkDeliveryReadinessTests: XCTestCase {
    private typealias Readiness = AgentSessionLinkDeliveryReadiness
    private typealias Snapshot = Readiness.Snapshot

    // MARK: - Ready shape

    func testFullyIdleHydratedExactlyBoundTargetIsReady() {
        XCTAssertEqual(Readiness.evaluate(snapshot: .ready), .ready)
    }

    /// The snapshot is target-only by construction. The user's exact direct grant is the delegation,
    /// so admission may never depend on anything about the caller: a `.ready` target is ready no
    /// matter what started the observer's turn, and there is no caller-derived field left to set.
    func testAdmissionIsDecidedEntirelyByTargetFacts() {
        XCTAssertTrue(Readiness.evaluate(snapshot: .ready).isReady)
        XCTAssertEqual(
            Set(Readiness.BlockReason.allCases),
            [
                .endpointInvalidated,
                .targetLoading,
                .targetRestoreUnavailable,
                .targetCreationIncomplete,
                .targetSubscriptionReadOnly,
                .targetNotIdle,
                .providerSwitchUnconfirmed,
                .providerHandoverNeedsReview
            ],
            "Only target lifecycle, creation, restoration, subscription, and busy state may refuse a send."
        )
    }

    // MARK: - Busy matrix

    func testEveryBusyBlockerIndividuallyPreventsDelivery() {
        let booleanBlockers: [(String, WritableKeyPath<Snapshot, Bool>)] = [
            ("runStateIsActive", \.runStateIsActive),
            ("terminalCommitInProgress", \.terminalCommitInProgress),
            ("stopInProgress", \.stopInProgress),
            ("mcpFollowUpRunPending", \.mcpFollowUpRunPending),
            ("pendingSelfCompact", \.pendingSelfCompact),
            ("isComposerSubmissionInFlight", \.isComposerSubmissionInFlight),
            ("isPreparingInitialWorktree", \.isPreparingInitialWorktree),
            ("isChangingExecutionLocation", \.isChangingExecutionLocation),
            ("hasWaitingPrompt", \.hasWaitingPrompt),
            ("hasPendingAskUser", \.hasPendingAskUser),
            ("hasPendingUserInputRequest", \.hasPendingUserInputRequest),
            ("hasPendingApproval", \.hasPendingApproval),
            ("hasPendingPermissionsRequest", \.hasPendingPermissionsRequest),
            ("hasPendingMCPElicitationRequest", \.hasPendingMCPElicitationRequest),
            ("hasPendingApplyEditsReview", \.hasPendingApplyEditsReview),
            ("hasPendingWorktreeMergeReview", \.hasPendingWorktreeMergeReview)
        ]
        for (name, keyPath) in booleanBlockers {
            var snapshot = Snapshot.ready
            snapshot[keyPath: keyPath] = true
            XCTAssertEqual(
                Readiness.evaluate(snapshot: snapshot),
                .blocked(.targetNotIdle),
                "\(name) must block delivery"
            )
        }

        let queueBlockers: [(String, WritableKeyPath<Snapshot, Int>)] = [
            ("pendingInstructionCount", \.pendingInstructionCount),
            ("pendingACPSteeringCount", \.pendingACPSteeringCount),
            ("pendingClaudeSteeringCount", \.pendingClaudeSteeringCount)
        ]
        for (name, keyPath) in queueBlockers {
            var snapshot = Snapshot.ready
            snapshot[keyPath: keyPath] = 1
            XCTAssertEqual(
                Readiness.evaluate(snapshot: snapshot),
                .blocked(.targetNotIdle),
                "\(name) must block delivery"
            )
        }
    }

    /// A pending review is a blocker even though neither review publisher is part of `runState`.
    /// These two were the easiest inputs to omit, and omitting them would let a send land while the
    /// user is mid-review.
    func testPendingReviewsBlockEvenWhenTheRunIsNotActive() {
        for keyPath in [\Snapshot.hasPendingApplyEditsReview, \Snapshot.hasPendingWorktreeMergeReview] {
            var snapshot = Snapshot.ready
            snapshot.runStateIsActive = false
            snapshot[keyPath: keyPath] = true
            XCTAssertEqual(Readiness.evaluate(snapshot: snapshot), .blocked(.targetNotIdle))
        }
    }

    // MARK: - Lifecycle precedence

    func testEndpointDriftOutranksEveryRetryableReason() {
        var snapshot = Snapshot.ready
        snapshot.endpointMatchesGrant = false
        snapshot.hasLoadedPersistedState = false
        snapshot.runStateIsActive = true
        XCTAssertEqual(
            Readiness.evaluate(snapshot: snapshot),
            .blocked(.endpointInvalidated),
            "A gone endpoint must never be reported as a retryable busy/loading state."
        )

        var closing = Snapshot.ready
        closing.isClosing = true
        XCTAssertEqual(Readiness.evaluate(snapshot: closing), .blocked(.endpointInvalidated))
    }

    func testHydrationAndRebindingAreRetryableRatherThanNotIdle() {
        var loading = Snapshot.ready
        loading.hasLoadedPersistedState = false
        XCTAssertEqual(Readiness.evaluate(snapshot: loading), .blocked(.targetLoading))

        var rebinding = Snapshot.ready
        rebinding.bindingTransitionInProgress = true
        XCTAssertEqual(Readiness.evaluate(snapshot: rebinding), .blocked(.targetLoading))
    }

    func testCompletedLoadLatchDoesNotAdmitUnfinishedCreationOrFailedRestoration() throws {
        var snapshot = Snapshot.ready
        let token = try XCTUnwrap(snapshot.restorationReadiness.bindingToken)
        let creationPhases: [AgentSessionRestorationReadiness.CreationState.Phase] = [
            .preparing,
            .readyToPersist(configurationStamp: Data("configured payload".utf8)),
            .failedBeforeConfiguration("Preparation failed.")
        ]
        for phase in creationPhases {
            snapshot.restorationReadiness = .creating(token, .init(
                workspaceID: UUID(), ownerID: UUID(), phase: phase
            ))
            XCTAssertTrue(snapshot.hasLoadedPersistedState)
            XCTAssertEqual(Readiness.evaluate(snapshot: snapshot), .blocked(.targetCreationIncomplete))
        }
        let failures: [AgentSessionRestorationReadiness.Failure] = [
            .missingPayload, .loadFailed, .sourceRevisionSuperseded
        ]
        for failure in failures {
            snapshot.restorationReadiness = .terminal(token, failure)
            XCTAssertEqual(Readiness.evaluate(snapshot: snapshot), .blocked(.targetRestoreUnavailable))
        }
        snapshot.restorationReadiness = .interrupted(token)
        XCTAssertEqual(Readiness.evaluate(snapshot: snapshot), .blocked(.targetRestoreUnavailable))
        let pendingStates: [AgentSessionRestorationReadiness] = [.unbound, .pending(token)]
        for pending in pendingStates {
            snapshot.restorationReadiness = pending
            XCTAssertEqual(Readiness.evaluate(snapshot: snapshot), .blocked(.targetLoading))
        }
    }

    func testBindingTransitionAndEndpointDriftOutrankPermanentRestorationFailure() throws {
        var snapshot = Snapshot.ready
        let token = try XCTUnwrap(snapshot.restorationReadiness.bindingToken)
        snapshot.restorationReadiness = .terminal(token, .loadFailed)
        snapshot.bindingTransitionInProgress = true
        XCTAssertEqual(Readiness.evaluate(snapshot: snapshot), .blocked(.targetLoading))
        snapshot.endpointMatchesGrant = false
        XCTAssertEqual(Readiness.evaluate(snapshot: snapshot), .blocked(.endpointInvalidated))
    }

    // MARK: - Failure vocabulary

    /// Terminal prior runs are idle. A completed/cancelled/failed run in a live session must stay
    /// sendable, which is exactly what makes oversight useful after a target finishes.
    func testTerminalPriorRunsRemainSendable() {
        var snapshot = Snapshot.ready
        snapshot.runStateIsActive = false
        snapshot.terminalCommitInProgress = false
        XCTAssertTrue(Readiness.evaluate(snapshot: snapshot).isReady)
    }

    func testReadOnlySubscriptionRefusesInputAndPermitsStoppingAnActiveRun() {
        var snapshot = Snapshot.ready
        snapshot.subscriptionAccountReadOnly = true
        XCTAssertEqual(Readiness.evaluate(snapshot: snapshot), .blocked(.targetSubscriptionReadOnly))
        snapshot.runStateIsActive = true
        XCTAssertEqual(Readiness.evaluate(snapshot: snapshot), .blocked(.targetSubscriptionReadOnly))
        XCTAssertEqual(AgentSessionLinkStopAdmission.classify(snapshot), .activeRun)
    }

    func testBlockReasonsMapOntoStableWireFailures() {
        for reason in Readiness.BlockReason.allCases {
            let failure = AgentSessionLinkSendFailure(reason)
            XCTAssertEqual(failure.rawValue, reason.rawValue)
            XCTAssertFalse(failure.message.isEmpty)
        }
        XCTAssertTrue(AgentSessionLinkSendFailure.targetNotIdle.isRetryable)
        XCTAssertTrue(AgentSessionLinkSendFailure.targetLoading.isRetryable)
        XCTAssertTrue(AgentSessionLinkSendFailure.persistenceFailed.isRetryable)
        XCTAssertFalse(AgentSessionLinkSendFailure.linkRevoked.isRetryable)
        XCTAssertFalse(AgentSessionLinkSendFailure.endpointInvalidated.isRetryable)
        XCTAssertFalse(AgentSessionLinkSendFailure.targetRestoreUnavailable.isRetryable)
        XCTAssertFalse(AgentSessionLinkSendFailure.targetCreationIncomplete.isRetryable)
        XCTAssertFalse(AgentSessionLinkSendFailure.targetSubscriptionReadOnly.isRetryable)
        XCTAssertFalse(AgentSessionLinkSendFailure.targetSubscriptionReadOnly.isDeliveryIndeterminate)
    }

    /// The retired transport refusal must not survive anywhere on the wire. A caller that still
    /// branches on the old string has to see it disappear rather than keep matching a dead case.
    func testRetiredCallerOriginRefusalIsAbsentFromTheWireVocabulary() {
        let retired = "cross_session_reply_requires_user_instruction"
        XCTAssertFalse(Readiness.BlockReason.allCases.map(\.rawValue).contains(retired))
        XCTAssertNil(AgentSessionLinkSendFailure(rawValue: retired))
    }
}
