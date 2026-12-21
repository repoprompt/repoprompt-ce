import Foundation
import Observation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

/// The explicit oversight wake signal for readiness inputs that publish nothing of their own.
///
/// Every input asserted here gates observed status or send-readiness. If one stops firing, a
/// overseen session can look idle to a cross-window observer while it is still committing a terminal
/// turn, draining a steering queue, mid-submission, rebinding, or not yet hydrated.
@MainActor
final class AgentSessionLinkObservationSignalTests: XCTestCase {
    private func makeSession() -> (AgentTabSession, () -> Int, AgentRuntimeSubscription) {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let counter = Counter()
        let subscription = session.observeMonitorObservationSignal { counter.value += 1 }
        return (session, { counter.value }, subscription)
    }

    private final class Counter {
        var value = 0
    }

    private func makeSubmitAttempt(for session: AgentTabSession) -> AgentComposerSubmitAttempt {
        AgentComposerSubmitAttempt(
            id: UUID(),
            target: AgentComposerSubmitTarget(
                tabID: session.tabID,
                route: .existingAgentSession,
                expectedSourceTabSessionIdentity: ObjectIdentifier(session),
                expectedSourceAgentSessionID: nil,
                expectedPersistentBindingIdentity: nil,
                expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
                expectedRunState: .idle,
                expectedRunID: nil,
                expectedRunAttemptID: nil,
                expectedSubmissionToken: session.composerSubmissionToken,
                expectedInitialStartLocation: nil
            ),
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: ""
        )
    }

    // MARK: - Non-replaying contract

    func testSignalDoesNotReplayToNewSubscribers() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        XCTAssertTrue(session.runLifecycle.beginTerminalCommit())

        // A non-replaying broadcaster is used precisely so a late subscriber does not
        // immediately receive a stale value and rebuild a snapshot for nothing.
        var received = 0
        let subscription = session.observeMonitorObservationSignal { received += 1 }
        defer { subscription.cancel() }
        XCTAssertEqual(received, 0)

        session.runLifecycle.completeTerminalCommit()
        XCTAssertEqual(received, 1)
    }

    func testAcceptedTurnClearsWaitingOnAndPublishesExactlyOnce() throws {
        let (session, count, cancellable) = makeSession()
        defer { cancellable.cancel() }
        session.oversight.waitingOn = try XCTUnwrap(DomainAgentSessionWaitingOn(
            summary: "external review",
            declaredAt: Date(timeIntervalSince1970: 1)
        ))

        session.clearAgentSessionLinkWaitingOnAfterAcceptedTurn()
        XCTAssertNil(session.oversight.waitingOn)
        XCTAssertEqual(count(), 1)

        session.clearAgentSessionLinkWaitingOnAfterAcceptedTurn()
        XCTAssertEqual(count(), 1)
    }

    // MARK: - Readiness inputs

    /// The terminal-commit phase is owned by `AgentRunAttemptLifecycle`, so this drives the phase
    /// through that owner rather than writing the (now read-only) `TabSession` projection.
    func testTerminalCommitTransitionsWake() {
        let (session, count, cancellable) = makeSession()
        defer { cancellable.cancel() }
        XCTAssertTrue(session.runLifecycle.beginTerminalCommit())
        XCTAssertTrue(session.terminalCommitInProgress)
        XCTAssertEqual(count(), 1)
        // A rejected re-entrant acquire changes nothing, so it must not wake an observer.
        XCTAssertFalse(session.runLifecycle.beginTerminalCommit())
        XCTAssertEqual(count(), 1)
        session.runLifecycle.completeTerminalCommit()
        XCTAssertFalse(session.terminalCommitInProgress)
        XCTAssertEqual(count(), 2)
    }

    /// An aborted commit is the other way the phase clears, and it must wake observers too:
    /// an overseen session that aborts settlement is no longer committing.
    func testAbortedTerminalCommitWakes() {
        let (session, count, cancellable) = makeSession()
        defer { cancellable.cancel() }
        XCTAssertTrue(session.runLifecycle.beginTerminalCommit())
        XCTAssertEqual(count(), 1)
        session.runLifecycle.abortTerminalCommit()
        XCTAssertFalse(session.terminalCommitInProgress)
        XCTAssertEqual(count(), 2)
    }

    func testFollowUpAndInstructionQueuesWake() {
        let (session, count, cancellable) = makeSession()
        defer { cancellable.cancel() }
        session.mcpFollowUpRunPending = true
        XCTAssertEqual(count(), 1)
        session.pendingInstructions.append("do the thing")
        XCTAssertEqual(count(), 2)
        session.pendingInstructions.removeAll()
        XCTAssertEqual(count(), 3)
    }

    func testClaudeSteeringQueueWakes() {
        let (session, count, cancellable) = makeSession()
        defer { cancellable.cancel() }
        session.pendingClaudeSteeringInstructions.append(
            AgentTabSession.ClaudeSteeringInstruction(
                id: UUID(),
                targetRunID: nil,
                targetRunAttemptID: nil,
                providerText: "steer",
                attachments: [],
                taggedFileAttachments: [],
                draftText: "steer",
                optimisticUserItemID: nil,
                createdAt: Date(timeIntervalSince1970: 0)
            )
        )
        XCTAssertEqual(count(), 1)
        session.pendingClaudeSteeringInstructions.removeAll()
        XCTAssertEqual(count(), 2)
    }

    func testComposerSubmissionInFlightTransitionsWake() {
        let (session, count, cancellable) = makeSession()
        defer { cancellable.cancel() }
        let attempt = makeSubmitAttempt(for: session)
        session.activeComposerSubmitAttempt = attempt
        XCTAssertTrue(session.isComposerSubmissionInFlight)
        XCTAssertEqual(count(), 1)

        // Replacing one in-flight attempt with another does not change what an observer can see.
        session.activeComposerSubmitAttempt = makeSubmitAttempt(for: session)
        XCTAssertEqual(count(), 1)

        session.activeComposerSubmitAttempt = nil
        XCTAssertFalse(session.isComposerSubmissionInFlight)
        XCTAssertEqual(count(), 2)
    }

    func testBindingTransitionAndHydrationWake() throws {
        let (session, count, cancellable) = makeSession()
        defer { cancellable.cancel() }
        session.hasLoadedPersistedState = true
        XCTAssertEqual(count(), 1)

        _ = session.beginPersistentBindingTransition()
        XCTAssertTrue(session.bindingTransitionInProgress)
        XCTAssertEqual(count(), 2)

        var installationReadiness: [AgentSessionRestorationReadiness] = []
        var installationTransitions: [Bool] = []
        let installationObserver = session.observeMonitorObservationSignal {
            installationReadiness.append(session.restorationReadiness)
            installationTransitions.append(session.bindingTransitionInProgress)
        }
        defer { installationObserver.cancel() }
        session.installPersistentSessionBinding(
            AgentPersistentSessionBindingIdentity(tabID: session.tabID, sessionID: UUID())
        )
        let bindingToken = try XCTUnwrap(session.currentRestorationBindingToken)
        XCTAssertFalse(session.bindingTransitionInProgress)
        // Installation settles the transition and then publishes the new binding's pending proof.
        XCTAssertEqual(installationTransitions, [false, false])
        XCTAssertEqual(installationReadiness, [.unbound, .pending(bindingToken)])
        XCTAssertEqual(count(), 4)
        XCTAssertFalse(session.permitsBoundOperationAndSave)
        installationObserver.cancel()

        // Actual restoration wakes observers even though the legacy load latch already reads true.
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertTrue(session.permitsBoundOperationAndSave)
        XCTAssertEqual(count(), 5)
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        XCTAssertEqual(count(), 5, "An unchanged restoration proof must not publish another wake")
    }

    func testObservableSessionIsolatesDraftKeystrokesAndTracksAttachmentAndRunStateChanges() {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let draftInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = session.draftText
            _ = session.draftMutationGeneration
        } onChange: {
            draftInvalidations.withLock { $0 += 1 }
        }

        let runStateInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = session.runState
        } onChange: {
            runStateInvalidations.withLock { $0 += 1 }
        }

        var stateChanges = 0
        let stateSub = session.observeStateChanges { stateChanges += 1 }
        defer { stateSub.cancel() }

        // Draft keystrokes must emit neither Observation invalidations nor session state broadcasts.
        session.draftText = "typing a prompt"
        XCTAssertEqual(draftInvalidations.withLock { $0 }, 0)
        XCTAssertEqual(runStateInvalidations.withLock { $0 }, 0)
        XCTAssertEqual(stateChanges, 0)

        // Lifecycle-only monitor signal must not emit presentation state changes.
        session.emitMonitorObservationSignal()
        XCTAssertEqual(stateChanges, 0)

        // Attachment notice updates trigger tracked attachment observation + state broadcasts.
        let attachmentInvalidations = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = session.attachmentNotice
        } onChange: {
            attachmentInvalidations.withLock { $0 += 1 }
        }
        session.attachmentNotice = (UUID(), "Attachment too large")
        XCTAssertEqual(attachmentInvalidations.withLock { $0 }, 1)
        XCTAssertEqual(stateChanges, 1)

        session.runState = .running
        XCTAssertEqual(runStateInvalidations.withLock { $0 }, 1)
        XCTAssertEqual(stateChanges, 2)

        // Initial readiness emission must notify only the newly added subscriber.
        var existingCount = 0
        let existingSub = session.observeMonitorReadinessChanges { existingCount += 1 }
        defer { existingSub.cancel() }
        var newcomerCount = 0
        let newcomerSub = session.observeMonitorReadinessChanges(emitInitial: true) { newcomerCount += 1 }
        defer { newcomerSub.cancel() }
        XCTAssertEqual(existingCount, 0)
        XCTAssertEqual(newcomerCount, 1)
    }
}
