import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentRunLifecycleContractsTests: XCTestCase {
    func testOwnershipCapturesImmutableTurnEpoch() {
        let sessionID = UUID()
        let epoch = AgentRunTurnEpoch(
            sessionID: sessionID,
            activationID: UUID(),
            registrationGeneration: 7,
            id: UUID(),
            ordinal: 3,
            continuityGeneration: 1,
            transitionKind: .relatedFollowUp
        )
        var tracker = AgentRunLifecycleTracker()
        let ownership = tracker.begin(
            tabID: UUID(),
            persistentSessionID: sessionID,
            turnEpoch: epoch
        )
        XCTAssertEqual(ownership.turnEpoch, epoch)
        XCTAssertEqual(tracker.activeOwnership?.turnEpoch, epoch)
    }

    func testHeartbeatAdvancesSignalTimeWithoutManufacturingRealProgress() {
        var tracker = AgentRunLifecycleTracker()
        let ownership = tracker.begin(
            tabID: UUID(),
            persistentSessionID: nil,
            timestampUptimeNanoseconds: 100
        )

        guard case let .accepted(providerSnapshot) = tracker.record(
            ownership: ownership,
            kind: .providerEvent,
            stage: .running,
            timestampUptimeNanoseconds: 200
        ) else {
            return XCTFail("Expected provider progress")
        }
        guard case let .accepted(heartbeatSnapshot) = tracker.record(
            ownership: ownership,
            kind: .heartbeat,
            stage: .running,
            timestampUptimeNanoseconds: 300
        ) else {
            return XCTFail("Expected heartbeat")
        }

        XCTAssertEqual(providerSnapshot.lastRealProgressUptimeNanoseconds, 200)
        XCTAssertEqual(heartbeatSnapshot.lastSignalUptimeNanoseconds, 300)
        XCTAssertEqual(heartbeatSnapshot.lastHeartbeatUptimeNanoseconds, 300)
        XCTAssertEqual(heartbeatSnapshot.lastRealProgressUptimeNanoseconds, 200)
    }

    @MainActor
    func testTerminalCommitRejectsStaleDrainAndDoesNotRepublishResolvedRevision() async throws {
        try await exerciseTerminalCommit(preservingStaleInput: nil)
    }

    @MainActor
    func testStalePublicationPreservesOnlyEditableQueuedInput() async throws {
        for preserve in [true, false] {
            try await exerciseTerminalCommit(preservingStaleInput: preserve)
        }
    }

    @MainActor
    func testResolvedTerminalCommitDispatchesOnlyOneQueuedInstruction() async throws {
        try await exerciseTerminalCommit(preservingStaleInput: nil, enqueue: true)
    }

    @MainActor
    func testTerminalPreparationCannotSettleOrAbortAReplacementAttempt() async throws {
        try await exerciseTerminalCommit(preservingStaleInput: nil, replaceDuringPreparation: true)
    }

    @MainActor
    private func exerciseTerminalCommit(
        preservingStaleInput preserve: Bool?,
        enqueue: Bool = false,
        replaceDuringPreparation: Bool = false
    ) async throws {
        let expected: AgentRunTerminalPublicationResult = preserve == nil ? .accepted(successorEpoch: nil) : .stale
        var starts = 0
        var removed = 0
        var pending = false
        let tabID = UUID()
        let lifecycle = AgentRunAttemptLifecycle()
        let ownership = lifecycle.beginAttempt(
            context: .init(tabID: tabID, persistentSessionID: nil)
        )
        let providerDrainGeneration: UInt64 = 7
        var publicationCount = 0
        var selfCompactTerminalObservations = 0
        final class TestTerminalBinding: AgentRunTerminalSessionBinding {
            let tabID: UUID
            let lifecycle: AgentRunAttemptLifecycle
            var terminalObservations: (any AgentRunTerminalObservationDelegate)?
            let providerDrainGeneration: UInt64
            let preserve: Bool?
            let enqueue: Bool
            let expected: AgentRunTerminalPublicationResult
            var onPublish: () -> Void
            var onStartFollowUp: () -> Void
            var onSelfCompactSettled: (AgentRunTerminalPublicationResult, @escaping AgentDispatchCondition) -> Void
            var onSetFollowUpPending: (Bool) -> Void
            var onRemoveFollowUp: () -> AgentRunPendingInstruction?

            init(
                tabID: UUID,
                lifecycle: AgentRunAttemptLifecycle,
                providerDrainGeneration: UInt64,
                preserve: Bool?,
                enqueue: Bool,
                expected: AgentRunTerminalPublicationResult,
                onPublish: @escaping () -> Void,
                onStartFollowUp: @escaping () -> Void,
                onSelfCompactSettled: @escaping (AgentRunTerminalPublicationResult, @escaping AgentDispatchCondition) -> Void,
                onSetFollowUpPending: @escaping (Bool) -> Void,
                onRemoveFollowUp: @escaping () -> AgentRunPendingInstruction?
            ) {
                self.tabID = tabID
                self.lifecycle = lifecycle
                self.providerDrainGeneration = providerDrainGeneration
                self.preserve = preserve
                self.enqueue = enqueue
                self.expected = expected
                self.onPublish = onPublish
                self.onStartFollowUp = onStartFollowUp
                self.onSelfCompactSettled = onSelfCompactSettled
                self.onSetFollowUpPending = onSetFollowUpPending
                self.onRemoveFollowUp = onRemoveFollowUp
            }

            func validatesOwnership(_ candidate: AgentRunOwnership, expectedRunID: UUID?) -> Bool {
                lifecycle.isCurrentAttempt(candidate, expectedRunID: expectedRunID)
            }

            var terminalTurnID: UUID? {
                nil
            }

            var queuedFollowUp: AgentRunPendingInstruction? {
                preserve != nil || enqueue ? "queued" : nil
            }

            func setFollowUpPending(_ value: Bool) {
                onSetFollowUpPending(value)
            }

            func removeFirstQueuedFollowUp() -> AgentRunPendingInstruction? {
                onRemoveFollowUp()
            }

            var preservesStaleQueuedInput: Bool {
                preserve == true
            }

            func appendError(_: String) {}
            func finishActiveState(ownership candidate: AgentRunOwnership, terminalState _: AgentSessionRunState, source _: String) {
                _ = lifecycle.endAttempt(ifCurrent: candidate)
            }

            func retainProcessRunIdentity(_: UUID, terminalTurnID _: UUID) {}
            var sourceItemsRevision: Int {
                3
            }

            var assistantDeltaFlushGeneration: UInt64 {
                5
            }

            var latestFailureText: String? {
                nil
            }

            func flushPendingAssistantDelta() {}
            func finalizeStreamingItems() {}
            func finalizePendingToolCalls(_: AgentSessionRunState) {}
            func finalizeNonCodexTurnUsage() {}
            func cancelPendingInteractions(reviewReason _: String) {}
            func finalizeAttachments(reservationID _: UUID?, disposition _: DomainAgentRunAttachmentTurnDisposition) {}
            func setAgentRunInactive() {}
            var onPrepare: () -> Void = {}
            var onApply: () -> Void = {}

            func prepareTerminalPublication(for _: AgentSessionRunState) async -> AgentRunTerminalPublicationStep? {
                onPrepare()
                return { self.onApply() }
            }

            func makeTerminalPublicationEnvelope(
                ownership _: AgentRunOwnership,
                terminalState _: AgentSessionRunState,
                expectedRunID _: UUID?,
                failureReason _: DomainAgentRunSnapshot.FailureReason?
            ) -> AgentRunTerminalPublicationEnvelope? {
                nil
            }

            func updateBindings() {}
            func notifyAgentTurnComplete() {}
            func scheduleSave() {}
            func publishTerminalCommit(
                revision _: AgentRunTerminalCommitRevision,
                successorKind _: AgentRunEpochTransitionKind?
            ) async -> AgentRunTerminalPublicationResult {
                onPublish()
                return expected
            }

            func startFollowUpRun(_: AgentRunPendingInstruction) {
                onStartFollowUp()
            }

            func onSelfCompactTerminalSettled(
                revision _: AgentRunTerminalCommitRevision,
                publicationResult result: AgentRunTerminalPublicationResult,
                teardownSettled: @escaping AgentDispatchCondition
            ) {
                onSelfCompactSettled(result, teardownSettled)
            }
        }
        let binding = TestTerminalBinding(
            tabID: tabID,
            lifecycle: lifecycle,
            providerDrainGeneration: providerDrainGeneration,
            preserve: preserve,
            enqueue: enqueue,
            expected: expected,
            onPublish: { publicationCount += 1 },
            onStartFollowUp: { starts += 1 },
            onSelfCompactSettled: { result, teardownSettled in
                XCTAssertEqual(result, expected)
                XCTAssertFalse(lifecycle.terminalCommitInProgress)
                XCTAssertTrue(teardownSettled())
                selfCompactTerminalObservations += 1
            },
            onSetFollowUpPending: { pending = $0 },
            onRemoveFollowUp: {
                removed += 1
                return enqueue ? "queued" : nil
            }
        )
        let barrier = AgentRunTerminalCommitBarrier()

        func request(drainGeneration: UInt64) -> AgentRunTerminalCommitBarrier.Request {
            AgentRunTerminalCommitBarrier.Request(
                binding: binding,
                ownership: ownership,
                expectedRunID: nil,
                terminalState: .completed,
                source: "test.terminalCommit",
                attachmentDisposition: .deleteFiles,
                finalizeNonCodexUsage: false,
                supportsFollowUp: preserve != nil || enqueue,
                notifyTurnComplete: false,
                providerDrainGeneration: drainGeneration
            )
        }

        let staleRevision = await barrier.commit(request(drainGeneration: providerDrainGeneration - 1))
        XCTAssertNil(staleRevision)
        XCTAssertEqual(publicationCount, 0)
        XCTAssertNil(lifecycle.lastTerminalCommitRevision)

        var applied = 0
        var replacement: AgentRunOwnership?
        binding.onPrepare = {
            XCTAssertTrue(lifecycle.isCurrentAttempt(ownership))
            XCTAssertFalse(lifecycle.terminalCommitInProgress)
            if replaceDuringPreparation {
                replacement = lifecycle.beginAttempt(context: .init(tabID: tabID, persistentSessionID: UUID()))
                XCTAssertTrue(lifecycle.beginTerminalCommit())
            }
        }
        binding.onApply = {
            applied += 1
            XCTAssertNil(lifecycle.activeOwnership)
            XCTAssertNil(lifecycle.lastTerminalCommitRevision)
        }
        let firstCandidate = await barrier.commit(request(drainGeneration: providerDrainGeneration))
        if replaceDuringPreparation {
            let newOwner = try XCTUnwrap(replacement)
            XCTAssertNil(firstCandidate)
            XCTAssertEqual(applied, 0)
            XCTAssertEqual(publicationCount, 0)
            XCTAssertNil(lifecycle.lastTerminalCommitRevision)
            XCTAssertTrue(lifecycle.isCurrentAttempt(newOwner))
            XCTAssertTrue(lifecycle.terminalCommitInProgress)
            lifecycle.abortTerminalCommit()
            return
        }
        XCTAssertEqual(applied, 1)
        let firstRevision = try XCTUnwrap(firstCandidate)
        XCTAssertEqual(publicationCount, 1)
        XCTAssertEqual(selfCompactTerminalObservations, 1)
        XCTAssertEqual(lifecycle.lastTerminalPublicationResult, expected)
        if let preserve {
            XCTAssertFalse(pending)
            XCTAssertEqual(removed, preserve ? 0 : 1)
        }

        let repeatedCandidate = await barrier.commit(request(drainGeneration: providerDrainGeneration))
        let repeatedRevision = try XCTUnwrap(repeatedCandidate)
        XCTAssertEqual(repeatedRevision, firstRevision)
        XCTAssertEqual(publicationCount, 1)
        if let preserve {
            XCTAssertEqual(removed, preserve ? 0 : 1, "a duplicate cannot discard the next queued instruction")
        }
        if enqueue { XCTAssertEqual(removed, 1) }
        XCTAssertEqual(starts, enqueue ? 1 : 0)
        XCTAssertEqual(selfCompactTerminalObservations, 2, "duplicate path must notify idempotent scheduler")
    }
}
