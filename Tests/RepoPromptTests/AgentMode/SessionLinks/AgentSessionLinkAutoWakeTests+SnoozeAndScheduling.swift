import Combine
import Foundation
import MCP
import Observation
import os
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
@testable import RepoPromptDomainRuntime
import RepoPromptInstrumentation
@testable import RepoPromptMCPServer
import RepoPromptRemoteProtocol
import RepoPromptSettingsCore
import RepoPromptTestSupport
@testable import RepoPromptWorkspaceContext
import XCTest

@MainActor
extension AgentSessionLinkAutoWakeTests {
    func testPreparingCancellationKeepsFinalizerAndSettlesWithoutConsumingLane() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let finalizer = Task { @MainActor in }
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = finalizer
        fixture.session.oversight.pendingAutoWake = preparing
        let itemCount = fixture.session.items.count

        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: reserved.observerEndpoint,
            reason: .settingDisabled
        )

        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertFalse(finalizer.isCancelled, "preparing cancellation must not cancel its only finalizer")

        let dispatchID = AgentSessionLinkPromptDispatchID.codexNativeSend(UUID())
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(
            for: fixture.session,
            dispatchID: dispatchID
        )
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(
            for: fixture.session,
            dispatchID: dispatchID
        )

        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(fixture.session.items.count, itemCount, "a pre-call cancellation writes no provider error or provenance row")
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
        XCTAssertNotNil(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID],
            "the unaccepted lane batch remains owed"
        )

        fixture.session.runState = .idle
        let readiness = AgentSessionLinkDeliveryReadiness.snapshot(
            session: fixture.session,
            endpointMatchesGrant: true,
            isClosing: false
        )
        XCTAssertEqual(AgentSessionLinkDeliveryReadiness.evaluate(snapshot: readiness), .ready)
    }

    /// An ordinary turn that happens to carry a lane batch is not a wake.
    ///
    /// It acknowledges the queue exactly as before, but it must not claim lane-update origin and must
    /// not write a provenance row for a turn the user started.
    func testAnOrdinaryDispatchCarryingALaneBatchIsNotTreatedAsAWake() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)

        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .claudeNativeSend(UUID())
        ))
        XCTAssertNotNil(claim.passive)
        let itemsBefore = fixture.session.items.count
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)

        XCTAssertEqual(
            fixture.session.items.count,
            itemsBefore,
            "an ordinary dispatch must not write a wake provenance row"
        )
    }

    // MARK: - Auto-wake snooze

    /// The canonical contract: a snoozed sole lane suppresses admission and nothing else, and its
    /// deadline re-drives the *retained* snapshot rather than fabricating one.
    func testSnoozedSoleLaneBlocksAdmissionUntilItsDeadlineRedrivesTheRetainedSnapshot() async throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        // Parked rather than dispatched: this test is about admission, not about the provider route.
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )

        // Activation publication: the lane is live and selectable, and nothing is owed yet.
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        let snoozed = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(snoozed.change, .snoozed)
        XCTAssertEqual(snoozed.projection?.remainingSeconds, 600)
        XCTAssertEqual(snoozed.projection?.origin, .user)
        XCTAssertFalse(snoozed.currentDispatchAlreadyStarted)

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "the only selected lane is snoozed, so nothing may admit an automatic turn"
        )
        XCTAssertNotNil(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID],
            "a snooze suppresses admission; it never discards, receipts, or baselines the queue"
        )
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
        let retainedRevision = fixture.viewModel
            .agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]?.queueRevision

        clock.advance(seconds: 600)
        try await AsyncTestWait.waitUntil("the deadline to re-drive the retained snapshot") {
            await MainActor.run { fixture.session.oversight.pendingAutoWake != nil }
        }
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty, "the due record is removed")
        XCTAssertNil(fixture.session.oversight.snoozeTaskToken)
        XCTAssertEqual(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]?.queueRevision,
            retainedRevision,
            "expiry reevaluates the accumulated snapshot; it never fabricates a status edge"
        )
    }

    /// The product promise stated directly: updates that pile up across *several* lanes while they
    /// are snoozed are all still there when the deadline re-drives, and the wake that follows carries
    /// every one of them rather than only the change that happened to arrive last.
    ///
    /// "A summary of all that was missed" means the queue's ordinary coalesced summary — one
    /// first-to-final interval per lane — which is the only thing the reducer has ever retained. It
    /// is deliberately not a replay of every intermediate transition.
    func testEveryLaneUpdateAccumulatedDuringASnoozeIsCarriedByTheWakeExpiryRedrives() async throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )

        // Both lanes live and selected, nothing owed yet, then both silenced.
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1]
        )
        for laneIndex in [0, 1] {
            let outcome = try requireSnoozeSuccess(
                mutateSnooze(
                    fixture,
                    endpoint: endpoint,
                    laneIndex: laneIndex,
                    command: .set(durationSeconds: 600)
                )
            )
            XCTAssertEqual(outcome.change, .snoozed)
        }

        // Three successive rounds of activity while both lanes are silenced.
        for (offset, revision) in [(10, UInt64(2)), (20, 3), (30, 4)] {
            try publishLane(
                fixture,
                linkSetRevision: 1,
                queueRevision: revision,
                targetIndices: [0, 1],
                laneIndices: [0, 1],
                edgeSequenceOffset: UInt64(offset)
            )
            XCTAssertNil(
                fixture.session.oversight.pendingAutoWake,
                "every selected lane is snoozed, so none of these rounds may start a turn"
            )
        }

        clock.advance(seconds: 600)
        try await AsyncTestWait.waitUntil("both deadlines to re-drive the accumulated snapshot") {
            await MainActor.run { fixture.session.oversight.pendingAutoWake != nil }
        }

        let attempt = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(
            Set(attempt.wakeFingerprint?.edges.map(\.reference) ?? []),
            Set([0, 1].map { Self.laneReference($0, generation: 1) }),
            "the wake expiry re-drove must account for every lane that changed while snoozed"
        )
        let snapshot = try XCTUnwrap(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]
        )
        XCTAssertEqual(
            Set(snapshot.entries.map(\.reference)),
            Set([0, 1].map { Self.laneReference($0, generation: 1) }),
            "nothing a snooze did may have removed accumulated content from the canonical queue"
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty)
    }

    /// Expiry is a reevaluation promise, not a delivery promise.
    func testDeadlineCreatesNoAttemptWhenTheQueueNoLongerHasDeliverableContent() async throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)

        // A natural turn receipted it, or the interval net-reverted: the lane survives, the content
        // does not.
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 3,
            targetIndices: [],
            laneIndices: [0]
        )

        clock.advance(seconds: 600)
        try await AsyncTestWait.waitUntil("the deadline task to settle") {
            await MainActor.run { fixture.session.oversight.autoWakeSnoozes.isEmpty }
        }
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "already receipted or net-reverted content is not a still-missed message"
        )
    }

    /// The expiry race, stated directly: an elapsed record is inactive everywhere *before* the
    /// deadline task has removed it, and a read never performs the removal itself.
    func testElapsedSnoozeIsInactiveForProjectionSchedulingAndTheFinalFenceBeforeCleanup() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )

        // The clock passes the deadline, but the deadline task is never allowed to run.
        clock.advanceWithoutFiring(seconds: 600)
        XCTAssertEqual(
            fixture.session.oversight.autoWakeSnoozes.count,
            1,
            "precondition: the record is elapsed but still present"
        )

        let projection = try requireSnoozeSuccess(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAutoWakeSnoozeProjection(
            endpoint: endpoint,
            targetSessionID: Self.targetID(0),
            expectedReference: Self.laneReference(0)
        ))
        XCTAssertNil(projection, "an elapsed record is not an active snooze")
        XCTAssertEqual(
            fixture.session.oversight.autoWakeSnoozes.count,
            1,
            "a projection read removes nothing"
        )
        XCTAssertNotNil(
            fixture.session.oversight.snoozeTaskToken,
            "a projection read cancels and re-arms nothing"
        )
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "a projection read never re-enters the wake pipeline"
        )

        // Scheduling agrees with the read: the elapsed record cannot block the next publication.
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))

        // And so does the final physical fence, which is the last gate before the transport.
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: claim.dispatchID
        ))
    }

    func testClearRemovesTheExactRecordAndRedrivesEvenWhenAlreadyClear() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)

        let cleared = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .clear)
        )
        XCTAssertEqual(cleared.change, .cleared)
        XCTAssertNil(cleared.projection)
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty)
        XCTAssertNil(fixture.session.oversight.snoozeTaskToken, "no deadline remains")
        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "clear performs the same immediate reevaluation the deadline would have"
        )

        // Already-clear still reevaluates: the promise is one normal-pipeline pass, not a state edge.
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .settingDisabled)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        let alreadyClear = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .clear)
        )
        XCTAssertEqual(alreadyClear.change, .alreadyClear)
        XCTAssertNil(alreadyClear.projection)
        let requeued = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotEqual(requeued.wakeID, reserved.wakeID)
    }

    /// The cap is a per-operation remaining horizon, never a lifetime cap, and the origin follows the
    /// deadline rather than the caller.
    func testLongAgentSnoozeAndUserDeadlineRemainExact() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0], selectedTargetIndices: [0])
        let agent = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 18000), origin: .agent))
        XCTAssertEqual(agent.projection?.remainingSeconds, 18000)
        XCTAssertFalse(AgentSessionLinkAutoWakeSnooze.uiDurationSeconds.contains(18000))
        clock.advanceWithoutFiring(seconds: 600)
        let remaining = try requireSnoozeSuccess(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAutoWakeSnoozeProjection(endpoint: endpoint, targetSessionID: Self.targetID(0), expectedReference: Self.laneReference(0)))
        XCTAssertEqual(remaining?.remainingSeconds, 17400)
        let user = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 86400), origin: .user))
        XCTAssertEqual(user.projection?.remainingSeconds, 86400)
        let shorter = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 60), origin: .agent))
        XCTAssertEqual(shorter.change, .alreadySnoozed)
        XCTAssertEqual(shorter.projection?.remainingSeconds, 86400)
        XCTAssertEqual(shorter.projection?.origin, .user)
        clock.advanceWithoutFiring(seconds: 86400)
        XCTAssertNil(try requireSnoozeSuccess(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAutoWakeSnoozeProjection(endpoint: endpoint, targetSessionID: Self.targetID(0), expectedReference: Self.laneReference(0))))
    }

    func testEachOperationCapsTheHorizonWhileRepeatedOperationsExtendIndefinitely() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1]
        )

        XCTAssertEqual(AgentSessionLinkAutoWakeSnooze.defaultDurationSeconds, 600)
        XCTAssertEqual(AgentSessionLinkAutoWakeSnooze.minimumDurationSeconds, 60)
        XCTAssertEqual(AgentSessionLinkAutoWakeSnooze.maximumDurationSeconds, 86400)

        let first = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            command: .set(durationSeconds: AgentSessionLinkAutoWakeSnooze.defaultDurationSeconds),
            origin: .user
        ))
        XCTAssertEqual(first.change, .snoozed)
        XCTAssertEqual(first.projection?.remainingSeconds, 600)

        // A shorter operation cannot shorten a live snooze, and cannot take over its origin.
        let shorter = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            command: .set(durationSeconds: 60),
            origin: .agent
        ))
        XCTAssertEqual(shorter.change, .alreadySnoozed)
        XCTAssertEqual(shorter.projection?.remainingSeconds, 600)
        XCTAssertEqual(shorter.projection?.origin, .user)

        clock.advanceWithoutFiring(seconds: 300)
        let extended = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            command: .set(durationSeconds: 86400),
            origin: .agent
        ))
        XCTAssertEqual(extended.change, .extended)
        XCTAssertEqual(extended.projection?.remainingSeconds, 86400)
        XCTAssertEqual(extended.projection?.origin, .agent, "moving the deadline takes over the origin")

        clock.advanceWithoutFiring(seconds: 300)
        let againExtended = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            command: .set(durationSeconds: 86400),
            origin: .user
        ))
        XCTAssertEqual(againExtended.change, .extended)
        XCTAssertEqual(
            againExtended.projection?.remainingSeconds,
            86400,
            "no single operation ever leaves more than 24 hours on the clock"
        )
        XCTAssertEqual(againExtended.projection?.origin, .user)

        // Out-of-range requests are clamped rather than silently creating an unbounded horizon.
        let clampedLow = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            laneIndex: 1,
            command: .set(durationSeconds: 5)
        ))
        XCTAssertEqual(clampedLow.projection?.remainingSeconds, 60)
        clock.advanceWithoutFiring(seconds: 60)
        let clampedHigh = try requireSnoozeSuccess(mutateSnooze(
            fixture,
            endpoint: endpoint,
            laneIndex: 1,
            command: .set(durationSeconds: 100_000)
        ))
        XCTAssertEqual(clampedHigh.projection?.remainingSeconds, 86400)
    }

    func testSnoozeMutationRefusesAStaleGenerationWrongTargetOrRetiredObserver() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])

        XCTAssertEqual(
            snoozeFailure(mutateSnooze(
                fixture,
                endpoint: endpoint,
                referenceGeneration: 2,
                command: .set(durationSeconds: 600)
            )),
            .staleReference,
            "a relinked generation is a different lane, not the same one"
        )
        XCTAssertEqual(
            snoozeFailure(fixture.viewModel.linkExecutionRuntime.agentSessionLinkMutateAutoWakeSnooze(
                endpoint: endpoint,
                targetSessionID: Self.targetID(1),
                expectedReference: Self.laneReference(0),
                command: .set(durationSeconds: 600),
                origin: .agent
            )),
            .staleReference,
            "the named target must be the target this reference actually names"
        )
        let superseded = DomainAgentSessionLinkEndpointIdentity(
            windowID: endpoint.windowID,
            workspaceID: endpoint.workspaceID,
            tabID: endpoint.tabID,
            sessionID: endpoint.sessionID,
            persistentBindingGeneration: endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration &+ 1
        )
        XCTAssertEqual(
            snoozeFailure(mutateSnooze(
                fixture,
                endpoint: superseded,
                command: .set(durationSeconds: 600)
            )),
            .observerUnavailable,
            "an in-place rebind keeps the session UUID; it must not keep the policy surface"
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty, "no refusal mutated state")

        // Set requires effective selection; clear stays available after deselection.
        fixture.session.oversight.autoWakeOnUpdates = false
        fixture.session.oversight.autoWakeTargetSessionIDs = [Self.targetID(0)]
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        fixture.session.oversight.autoWakeTargetSessionIDs = []
        XCTAssertEqual(
            snoozeFailure(mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))),
            .laneNotEffectivelySelected
        )
        XCTAssertEqual(
            fixture.session.oversight.autoWakeSnoozes.count,
            1,
            "a deselected lane keeps its live snooze rather than silently losing it"
        )
        XCTAssertEqual(
            try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .clear)).change,
            .cleared
        )
    }

    func testUnlinkAndRelinkLeaveTheNewGenerationUnsnoozed() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )

        // Unlink: the reference is no longer current, so the record is pruned by the next publication.
        try publishLane(
            fixture,
            linkSetRevision: 2,
            queueRevision: 2,
            targetIndices: [],
            laneIndices: [1],
            selectedTargetIndices: [1]
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty)
        XCTAssertNil(fixture.session.oversight.snoozeTaskToken)

        // Relink under a new generation: the replacement lane starts unsnoozed, and the retired
        // generation is not readable through it.
        try publishLane(
            fixture,
            linkSetRevision: 3,
            queueRevision: 3,
            targetIndices: [],
            laneIndices: [0],
            referenceGeneration: 2
        )
        XCTAssertNil(try requireSnoozeSuccess(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAutoWakeSnoozeProjection(
            endpoint: endpoint,
            targetSessionID: Self.targetID(0),
            expectedReference: Self.laneReference(0, generation: 2)
        )))
        XCTAssertEqual(
            snoozeFailure(mutateSnooze(
                fixture,
                endpoint: endpoint,
                referenceGeneration: 1,
                command: .set(durationSeconds: 600)
            )),
            .staleReference
        )
    }

    func testRebindAndTeardownRetireSnoozeStateAndItsDeadlineToken() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, targetIndices: [], laneIndices: [0])
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )

        // A record filed under a superseded incarnation of the same session UUID.
        let superseded = DomainAgentSessionLinkEndpointIdentity(
            windowID: endpoint.windowID,
            workspaceID: endpoint.workspaceID,
            tabID: endpoint.tabID,
            sessionID: endpoint.sessionID,
            persistentBindingGeneration: endpoint.persistentBindingGeneration,
            bindingTransitionGeneration: endpoint.bindingTransitionGeneration &+ 1
        )
        let supersededKey = AgentSessionLinkAutoWakeSnoozeKey(
            observerEndpoint: superseded,
            reference: Self.laneReference(0)
        )
        fixture.session.oversight.autoWakeSnoozes[supersededKey] =
            AgentSessionLinkAutoWakeSnoozeRecord(
                key: supersededKey,
                deadline: ContinuousClock.now.advanced(by: .seconds(600)),
                origin: .agent
            )

        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPruneAutoWakeSnoozeState()
        XCTAssertNil(
            fixture.session.oversight.autoWakeSnoozes[supersededKey],
            "a replacement incarnation never inherits its predecessor's suppression"
        )
        XCTAssertEqual(fixture.session.oversight.autoWakeSnoozes.count, 1)
        XCTAssertNotNil(fixture.session.oversight.snoozeTaskToken)

        fixture.session.cancelEphemeralRuntimeState()
        XCTAssertTrue(fixture.session.oversight.autoWakeSnoozes.isEmpty)
        XCTAssertNil(fixture.session.oversight.snoozeTaskToken)
        XCTAssertNil(fixture.session.oversight.snoozeDeadlineTask)
    }

    /// Snooze suppresses *admission*, not delivery: another lane's wake still ships the snoozed lane's
    /// update, and the accepted row names it because it was rendered.
    func testAnUnsnoozedLaneAdmitsAndDeliversTheSnoozedLanesUpdate() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1]
        )
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [0, 1],
            laneIndices: [0, 1],
            edgeSequenceOffset: 10,
            selectedTargetIndices: [0, 1]
        )
        let reserved = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "an unsnoozed lane admits the unchanged canonical batch"
        )
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        let delivered = try Set(XCTUnwrap(claim.passive).receipt.deliveredStatuses.map(\.reference))
        XCTAssertTrue(
            delivered.contains(Self.laneReference(0)),
            "the canonical batch is never filtered by snooze state"
        )
        XCTAssertTrue(delivered.contains(Self.laneReference(1)))

        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(claim)
        let row = try XCTUnwrap(fixture.session.items.first { $0.id == reserved.wakeID })
        XCTAssertEqual(
            row.laneUpdateDisplayAttribution?.attributedLaneCount,
            2,
            "the accepted row names every delivered lane, hitchhikers included"
        )
        XCTAssertEqual(
            fixture.session.oversight.autoWakeSnoozes.count,
            1,
            "delivering a snoozed lane's update does not clear its snooze"
        )
    }

    func testPureOverflowCannotAdmitWhileAnyLiveLaneIsSnoozed() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1]
        )
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            targetIndices: [],
            laneIndices: [0, 1],
            overflow: 2,
            selectedTargetIndices: [0, 1]
        )
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "unattributed overflow may have come from the lane the user just silenced"
        )

        _ = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .clear))
        XCTAssertNotNil(
            fixture.session.oversight.pendingAutoWake,
            "with every live lane selected and unsnoozed, overflow admits on its own again"
        )
    }

    func testASnoozeDuringDispatchSucceedsWithoutRetractingThePhysicalCall() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var dispatching = reserved
        dispatching.phase = .dispatching
        dispatching.attemptedFingerprint = reserved.wakeFingerprint
        dispatching.physicalOutcome = .ambiguous
        dispatching.task = nil
        fixture.session.oversight.pendingAutoWake = dispatching

        let outcome = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(outcome.change, .snoozed)
        XCTAssertTrue(outcome.currentDispatchAlreadyStarted)
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.phase,
            .dispatching,
            "a snooze applies to later admission and never retracts a call that may be in flight"
        )

        let cleared = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .clear))
        XCTAssertEqual(cleared.change, .cleared)
        XCTAssertTrue(cleared.currentDispatchAlreadyStarted)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
    }

    func testASnoozeRetractsAPreparingWakeAndTheFinalFenceThenRefusesIt() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.phase,
            .cancelledBeforeDispatch,
            "preparation owns the only finalizer that can prove no transport call happened"
        )
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNil(
            fixture.session.oversight.suppressedWakeFingerprint,
            "a refusal before the transport boundary suppresses nothing"
        )
    }

    /// Clearing a snooze that retracted a *preparing* wake must not dismantle the provider fence.
    ///
    /// The tombstone is what keeps an in-flight provider path fenced: providers mint their own
    /// dispatch IDs, and `agentSessionLinkEffectiveDispatchID` rewrites one to the wake's identity
    /// only while an attempt exists in a dispatch phase. Retiring the tombstone to make room for a
    /// successor therefore looks like tidying up and is actually an unfencing — the still-preparing
    /// call would take the ordinary-dispatch early return and deliver the snoozed lane with no claim
    /// and no provenance row. The reevaluation a clear owes is replayed after the tombstone's own
    /// finalizer settles instead.
    func testClearingASnoozeWhileAWakePreparesKeepsTheProviderFenceIntact() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        _ = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: .clear))
        // Still tombstoned, still the same identity: the clear reevaluated, and reevaluating is not a
        // licence to release a fence a provider call may still be behind.
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        // The load-bearing consequence: a provider's *own* dispatch ID is still rewritten to the
        // wake's, so the fence still sees it and still refuses.
        let providerDispatchID = AgentSessionLinkPromptDispatchID.codexNativeSend(UUID())
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkEffectiveDispatchID(
                for: fixture.session,
                dispatchID: providerDispatchID
            ).autoWakeID,
            reserved.wakeID
        )
        // Asserted before the acquire, which legitimately spends the tombstone: the teardown-safe
        // restatement of the same rule has to see it too, or a teardown mid-dispatch becomes the one
        // path that lets an empty wake turn through.
        XCTAssertTrue(AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(
            fixture.session,
            providerDispatchID
        ))
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: providerDispatchID
        ))
        let successor = try XCTUnwrap(
            fixture.session.oversight.pendingAutoWake,
            "spending the tombstone must drain the clear reevaluation it absorbed"
        )
        XCTAssertNotEqual(successor.wakeID, reserved.wakeID)

        // The successor absorbs later queue movement rather than creating a second reservation.
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 10)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, successor.wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.queueRevision, 2)
    }

    /// Losing the admission basis a *second* time must not release the fence.
    ///
    /// The sibling test above clears the snooze, which restores the basis and never reaches the
    /// basis-lost path — so it passes either way. This one keeps the lane snoozed and publishes
    /// again, which is the ordinary case: `cancel` is not idempotent across phases, and a second
    /// cancel of an already-tombstoned attempt falls through to clearing the slot. That would delete
    /// the dispatch-ID rewrite while a provider path is still preparing, and the snoozed lane would
    /// then wake the model unfenced — no claim, no provenance row.
    func testLosingTheAdmissionBasisAgainWhileTombstonedKeepsTheFence() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        // The snoozed lane goes on being noisy. Every one of these re-drives the absorb branch and
        // finds no admission basis, because the only selected lane is still snoozed.
        for (offset, revision) in [(10, UInt64(2)), (20, 3)] {
            try publishLane(
                fixture,
                linkSetRevision: 1,
                queueRevision: revision,
                edgeSequenceOffset: UInt64(offset)
            )
            XCTAssertEqual(
                fixture.session.oversight.pendingAutoWake?.wakeID,
                reserved.wakeID,
                "the tombstone must survive a repeated basis loss"
            )
            XCTAssertEqual(
                fixture.session.oversight.pendingAutoWake?.phase,
                .cancelledBeforeDispatch
            )
        }
        // An extension re-drives it too, and so does an idempotent repeat.
        for command in [
            AgentSessionLinkAutoWakeSnoozeCommand.set(durationSeconds: 1200),
            .set(durationSeconds: 60)
        ] {
            _ = try requireSnoozeSuccess(mutateSnooze(fixture, endpoint: endpoint, command: command))
            XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        }

        // The consequence the fence exists for: a provider's own dispatch ID still resolves to the
        // wake, so the still-preparing call is still refused.
        let providerDispatchID = AgentSessionLinkPromptDispatchID.codexNativeSend(UUID())
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkEffectiveDispatchID(
                for: fixture.session,
                dispatchID: providerDispatchID
            ).autoWakeID,
            reserved.wakeID
        )
        XCTAssertTrue(AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(
            fixture.session,
            providerDispatchID
        ))
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: providerDispatchID
        ))
    }

    /// Kept for the acquire-side settlement of an explicitly identified wake.
    func testAcquiringATombstonedWakeByItsOwnIdentityRefusesAndReleasesIt() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        fixture.session.runState = .running
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        var preparing = reserved
        preparing.phase = .preparingDispatch
        preparing.task = nil
        fixture.session.oversight.pendingAutoWake = preparing

        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)

        // The acquire path is the one place a tombstone is released synchronously: the provider
        // reached its transport boundary, was refused, and the identity is spent.
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNil(
            fixture.session.oversight.suppressedWakeFingerprint,
            "a refusal before the transport boundary suppresses nothing"
        )
    }

    /// Many records, one task: even a cancelled predecessor resumed normally cannot re-arm or
    /// expire the replacement's records. This exercises cancellation, not token-only invalidation.
    func testOneNearestDeadlineTaskSurvivesExtensionAndACancelledDeadlineCannotRearmItsReplacement() async throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0, 1],
            selectedTargetIndices: [0, 1]
        )
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, laneIndex: 1, command: .set(durationSeconds: 1200))
        )
        let firstDeadline = clock.instant.advanced(by: .seconds(600))
        // Cancellation reaps clock sleepers asynchronously; a yield budget is not a drain.
        try await AsyncTestWait.waitUntil("two records to share only the nearest deadline") {
            await MainActor.run { clock.pendingDeadlines == [firstDeadline] }
        }
        let firstToken = try XCTUnwrap(fixture.session.oversight.snoozeTaskToken)
        let firstTask = try XCTUnwrap(fixture.session.oversight.snoozeDeadlineTask)
        let resumedBeforeExtension = clock.resumedSleepCount
        let replacementDeadline = clock.instant.advanced(by: .seconds(1200))
        let extendedDeadline = clock.instant.advanced(by: .seconds(3600))

        // No suspension between cancellation and firing: the old sleeper resumes successfully
        // before its asynchronous cancellation cleanup can reap it.
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 3600))
        )
        let replacementToken = try XCTUnwrap(fixture.session.oversight.snoozeTaskToken)
        XCTAssertNotEqual(replacementToken, firstToken)
        clock.advance(seconds: 600)
        XCTAssertEqual(clock.resumedSleepCount, resumedBeforeExtension + 1, "the superseded sleeper actually resumed")
        await firstTask.value

        try await AsyncTestWait.waitUntil("the replacement deadline and cancelled sleepers to settle") {
            await MainActor.run { clock.pendingDeadlines == [replacementDeadline] }
        }
        XCTAssertEqual(
            fixture.session.oversight.snoozeTaskToken,
            replacementToken,
            "the completed cancelled task cannot re-arm the replacement"
        )
        XCTAssertEqual(
            fixture.session.oversight.autoWakeSnoozes.count,
            2,
            "the cancelled 600s arming cannot expire the records its replacement owns"
        )

        clock.advance(seconds: 600)
        try await AsyncTestWait.waitUntil("the surviving deadline to expire only the due record") {
            await MainActor.run {
                fixture.session.oversight.autoWakeSnoozes.count == 1
                    && clock.pendingDeadlines == [extendedDeadline]
            }
        }
        XCTAssertNotNil(
            fixture.session.oversight.autoWakeSnoozes[AgentSessionLinkAutoWakeSnoozeKey(
                observerEndpoint: endpoint,
                reference: Self.laneReference(0)
            )],
            "the extended record survives its predecessor's deadline"
        )
        XCTAssertNotNil(
            fixture.session.oversight.snoozeTaskToken,
            "a remaining record keeps exactly one armed deadline"
        )
    }

    // MARK: - Routine wake interval and Wake now

    /// Deferred routine content is not consumed, and its own deadline releases it without another
    /// target edge — which is the whole difference between an interval and a dropped update.
    func testRoutineIntervalDefersRoutineWakesAndExpiresWithoutAnotherPublication() async throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try enableRoutineInterval(fixture, clock: clock, seconds: 300)

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "routine content inside the interval reserves nothing"
        )
        let intervalDeadline = clock.instant.advanced(by: .seconds(300))
        try await AsyncTestWait.waitUntil("only the shared deadline to carry the interval") {
            await MainActor.run { clock.pendingDeadlines == [intervalDeadline] }
        }
        XCTAssertEqual(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]?.entries.count,
            1,
            "deferral is admission-only: the queue still holds the update"
        )

        clock.advance(seconds: 300)
        try await AsyncTestWait.waitUntil("the interval deadline to re-drive the retained snapshot") {
            await MainActor.run { fixture.session.oversight.pendingAutoWake != nil }
        }
        let admitted = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(admitted.admissionBasis, .routineStatusOrOverflow)
        XCTAssertEqual(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]?.queueRevision,
            1,
            "no second publication was required"
        )
    }

    /// The interval measures from the transport boundary: stamped once per attempt, stamped even
    /// while limiting is off, and never stamped by a dispatch that provably did not happen.
    func testOversightWakesStampOnlyTheirFirstPhysicalAcquisition() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        XCTAssertFalse(fixture.session.oversight.routineWakeIntervalEnabled)

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertNil(fixture.session.oversight.lastOversightWakeDispatch, "reservation stamps nothing")

        XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: reserved.wakeID))
        let stamped = try XCTUnwrap(fixture.session.oversight.lastOversightWakeDispatch)
        XCTAssertEqual(stamped.instant, clock.instant)
        XCTAssertEqual(stamped.observerEndpoint, reserved.observerEndpoint)

        clock.advanceWithoutFiring(seconds: 120)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(
            for: fixture.session,
            dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertEqual(
            fixture.session.oversight.lastOversightWakeDispatch,
            stamped,
            "a re-entrant acquire for the same dispatch must not restamp"
        )

        let notAttempted = try makeFixture()
        installSnoozeClock(notAttempted)
        try publishInventory(notAttempted, revision: 1)
        notAttempted.session.oversight.autoWakeOnUpdates = true
        try publishLane(notAttempted, linkSetRevision: 1, queueRevision: 1)
        let pending = try XCTUnwrap(notAttempted.session.oversight.pendingAutoWake)
        notAttempted.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(
            for: notAttempted.session,
            dispatchID: .autoWake(wakeID: pending.wakeID)
        )
        XCTAssertNil(
            notAttempted.session.oversight.lastOversightWakeDispatch,
            "a definite no-call leaves the interval untouched"
        )
    }

    /// Purposeful attention admits inside the window without changing the preference, and its own
    /// dispatch restarts the interval like any other oversight wake.
    func testPurposefulAttentionBypassesTheRoutineIntervalAndRestartsIt() throws {
        for reason in [AttentionReason.requestedAttention, .needsUser] {
            try assertAttentionBypassesRoutineInterval(reason)
        }
    }

    /// Enabling the limit is a policy change like selection or snooze: it retracts a merely scheduled
    /// routine attempt, and it must never clear a tombstone that still fences a provider path.
    func testEnablingTheIntervalRetractsAScheduledRoutineWakeButNeverATombstone() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertNotNil(fixture.session.oversight.pendingAutoWake)

        fixture.session.oversight.lastOversightWakeDispatch = AgentSessionLinkOversightWakeDispatch(
            observerEndpoint: endpoint,
            instant: clock.instant
        )
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetRoutineWakeInterval(
            enabled: true,
            seconds: 300,
            for: endpoint
        ))
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "a scheduled routine attempt loses its basis to the new limit"
        )

        let fenced = try makeFixture()
        let fencedClock = installSnoozeClock(fenced)
        try publishInventory(fenced, revision: 1)
        fenced.session.oversight.autoWakeOnUpdates = true
        let fencedEndpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fenced.viewModel,
            tabID: fenced.tabID
        )
        try publishLane(fenced, linkSetRevision: 1, queueRevision: 1)
        var preparing = try XCTUnwrap(fenced.session.oversight.pendingAutoWake)
        preparing.task?.cancel()
        preparing.task = nil
        preparing.phase = .preparingDispatch
        fenced.session.oversight.pendingAutoWake = preparing
        fenced.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(
            for: fencedEndpoint,
            reason: .eligibilityLost
        )
        XCTAssertEqual(
            fenced.session.oversight.pendingAutoWake?.phase,
            .cancelledBeforeDispatch
        )

        fenced.session.oversight.lastOversightWakeDispatch = AgentSessionLinkOversightWakeDispatch(
            observerEndpoint: fencedEndpoint,
            instant: fencedClock.instant
        )
        for seconds in [300, 900] {
            XCTAssertTrue(fenced.viewModel.agentSessionLinkSetRoutineWakeInterval(
                enabled: true,
                seconds: seconds,
                for: fencedEndpoint
            ))
            XCTAssertEqual(
                fenced.session.oversight.pendingAutoWake?.phase,
                .cancelledBeforeDispatch,
                "repeated interval changes must not clear the transport fence"
            )
        }
    }

    /// The user's own one-shot processes what routine policy is refusing, and changes none of it.
    func testWakeNowProcessesDeselectedAndSnoozedLanesWithoutChangingPolicy() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        _ = try requireSnoozeSuccess(
            mutateSnooze(fixture, endpoint: endpoint, command: .set(durationSeconds: 600))
        )
        fixture.session.oversight.autoWakeOnUpdates = false
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 2,
            edgeSequenceOffset: 10,
            selectedTargetIndices: []
        )
        try enableRoutineInterval(fixture, clock: clock, seconds: 300)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "precondition: selection, snooze, and the interval all refuse this content"
        )

        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint),
            .scheduled
        )
        let manual = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(manual.isManual)
        XCTAssertNil(manual.requiredAttentionOccurrence)
        XCTAssertFalse(fixture.session.oversight.autoWakeOnUpdates)
        XCTAssertTrue(fixture.session.oversight.autoWakeTargetSessionIDs.isEmpty)
        XCTAssertEqual(fixture.session.oversight.autoWakeSnoozes.count, 1, "the snooze is untouched")
        XCTAssertTrue(fixture.session.oversight.routineWakeIntervalEnabled)
        XCTAssertEqual(fixture.session.oversight.routineWakeIntervalSeconds, 300)
        XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint)
    }

    /// Wake now answers for the instant it was clicked: it never queues itself behind a busy turn and
    /// never adds a second reservation.
    func testWakeNowRefusesBusyObserversAndRepeatedClicks() throws {
        let empty = try makeFixture()
        try publishInventory(empty, revision: 1)
        let emptyEndpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            empty.viewModel,
            tabID: empty.tabID
        )
        XCTAssertEqual(
            empty.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: emptyEndpoint),
            .refused(.noPendingUpdates)
        )
        XCTAssertNil(empty.session.oversight.pendingAutoWake)

        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)

        fixture.session.runState = .running
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint),
            .refused(.sessionBusy)
        )
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "a busy refusal stores nothing to run later"
        )

        fixture.session.runState = .idle
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint),
            .scheduled
        )
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint),
            .refused(.alreadyWaking)
        )
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.wakeID,
            reserved.wakeID,
            "a second click cannot replace the reservation the first one made"
        )
    }

    /// Manual permission is scoped to its own attempt: it processes a shape that already failed, and
    /// leaves that failure suppressed for every later automatic publication.
    func testManualWakeIgnoresFailureSuppressionWithoutClearingIt() throws {
        let fixture = try makeFixture()
        installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(
            fixture.viewModel,
            tabID: fixture.tabID
        )
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let failedShape = reserved.wakeFingerprint
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
        fixture.session.oversight.suppressWake(failedShape, producerWakeID: UUID())

        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "precondition: the automatic path is suppressed for this exact shape"
        )

        XCTAssertEqual(
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint),
            .scheduled
        )
        XCTAssertTrue(try XCTUnwrap(fixture.session.oversight.pendingAutoWake).isManual)
        XCTAssertEqual(
            fixture.session.oversight.suppressedWakeFingerprint,
            failedShape,
            "the manual attempt ignores suppression without clearing it"
        )

        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 3)
        XCTAssertNil(
            fixture.session.oversight.pendingAutoWake,
            "manual permission dies with its attempt rather than re-arming automatic retries"
        )
    }

    func testManualWakeRetriesSuppressedAttentionThroughPhysicalAcquisition() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [attention]
        )
        let failedShape = try XCTUnwrap(fixture.session.oversight.pendingAutoWake).wakeFingerprint
        fixture.viewModel.linkExecutionRuntime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
        fixture.session.oversight.suppressWake(failedShape, producerWakeID: UUID())

        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
        let manual = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: manual.wakeID))
        XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, failedShape)
    }

    func testManualWakePhysicalFailurePreservesAutomaticSuppression() throws {
        for hasPriorSuppression in [false, true] {
            let fixture = try makeFixture()
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = false
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
            let original = hasPriorSuppression ? try XCTUnwrap(
                fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]
            ).wakeEligibilityFingerprint : nil
            fixture.session.oversight.suppressWake(original, producerWakeID: UUID())
            try publishLane(
                fixture, linkSetRevision: 1, queueRevision: 2,
                edgeSequenceOffset: 1, selectedTargetIndices: []
            )
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
            let manual = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
            XCTAssertNotEqual(manual.wakeFingerprint, original)
            XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: manual.wakeID))
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(
                for: fixture.session, dispatchID: .autoWake(wakeID: manual.wakeID)
            )
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            XCTAssertEqual(
                fixture.session.oversight.suppressedWakeFingerprint, original,
                "manual failure must preserve automatic suppression, including nil"
            )
        }
    }

    func testManualWakeBecomingBusyRedrivesAbsorbedAttention() async throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = false
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
        let manual = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let task = try XCTUnwrap(manual.task)
        try publishLane(
            fixture, linkSetRevision: 1, queueRevision: 2,
            selectedTargetIndices: [], attentionRequests: [Self.attentionRequest(0)]
        )
        fixture.session.runState = .running
        await task.value
        let successor = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotEqual(successor.wakeID, manual.wakeID)
        XCTAssertFalse(successor.isManual)
        XCTAssertNotNil(successor.requiredAttentionOccurrence)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertEqual(fixture.session.runState, .running, "attention must wait for readiness, not interrupt")
    }

    func testManualWakeCannotAdmitAReplacementQueueEpoch() throws {
        let fixture = try makeFixture()
        try publishInventory(fixture, revision: 1)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1, selectedTargetIndices: [])
        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.admissionBasis, .manual)

        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            selectedTargetIndices: [],
            queueEpoch: UUID()
        )
        XCTAssertNil(fixture.session.oversight.pendingAutoWake, "the new epoch requires ordinary admission")
    }

    func testRoutineCountdownOnlyAppearsForOtherwiseEligiblePendingContent() throws {
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try enableRoutineInterval(fixture, clock: clock, seconds: 300)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        func projection() -> AgentMonitorPendingUpdates {
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkPendingUpdatesProjection(for: endpoint, outbound: [])
        }
        XCTAssertNil(projection().routineWakeDeferredUntil, "an empty queue schedules no wake")
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertEqual(projection().routineWakeDeferredUntil, clock.wallNow.addingTimeInterval(300))

        fixture.session.runState = .running
        XCTAssertNil(projection().routineWakeDeferredUntil, "busy is another gate")
        fixture.session.runState = .idle
        fixture.session.oversight.autoWakeOnUpdates = false
        XCTAssertNil(projection().routineWakeDeferredUntil, "deselected content cannot promise a wake")
        fixture.session.oversight.autoWakeOnUpdates = true
        try fixture.session.oversight.suppressWake(XCTUnwrap(
            fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]
        ).wakeEligibilityFingerprint, producerWakeID: UUID())
        XCTAssertNil(projection().routineWakeDeferredUntil, "failure suppression has no timed retry")
        fixture.session.oversight.clearWakeSuppression()
        XCTAssertEqual(fixture.viewModel.linkExecutionRuntime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
        XCTAssertNil(projection().routineWakeDeferredUntil, "an existing attempt is not a countdown")
    }

    func testBusyPeriodicObserverSkipsEligibilityButMaintainsPreparingAttempt() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        fixture.session.runState = .running
        var probes = 0
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { _ in
            probes += 1
            return true
        }
        for _ in 0 ..< 20 {
            fixture.session.noteMonitorObservationInputsChanged()
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        }
        await settleSnoozeTasks()
        XCTAssertEqual(probes, 0)
        XCTAssertNil(fixture.session.oversight.periodicDeadline)
        fixture.session.runState = .completed
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        fixture.session.runState = .running
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { _ in false }
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
    }

    func testPeriodicCommittedDeletionFencesPreparedProducerBeforeCleanup() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let host = LiveWindowEndpointHost()
        host.register(fixture.viewModel, windowID: endpoint.windowID)
        let bridge = AgentSessionLinkRuntimeBridge(authority: DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(
            runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: Date(timeIntervalSince1970: 0)
        )), host: host)
        let registry = AgentSessionDeletionRegistry.shared
        let oldCommit = registry.commitObserver
        let oldChange = registry.changeObserver
        let oldInvalidation = AgentSessionLinkInvalidationSink.invalidateBinding
        let oldReadiness = AgentSessionLinkCandidateReadinessSignal.onChange
        let oldExact = AgentSessionLinkLocationInvalidationSink.refreshExactTargets
        let oldObserved = AgentSessionLinkLocationInvalidationSink.refreshObservedTargets
        bridge.attach(host: host)
        defer {
            registry.commitObserver = oldCommit
            registry.changeObserver = oldChange
            AgentSessionLinkInvalidationSink.invalidateBinding = oldInvalidation
            AgentSessionLinkCandidateReadinessSignal.onChange = oldReadiness
            AgentSessionLinkLocationInvalidationSink.refreshExactTargets = oldExact
            AgentSessionLinkLocationInvalidationSink.refreshObservedTargets = oldObserved
            fixture.session.oversight.retirePeriodicScheduling()
        }
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { bridge.isPeriodicWakeObserverLive(for: $0) }
        let failed = try registry.beginDurableDeletion(sessionID: fixture.sessionID)
        registry.didFailDurableDeletion(failed)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPeriodicWakeIsEligible(fixture.session, endpoint: endpoint))
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        // Hold the producer at the physical-dispatch boundary. Readiness reconciliation is
        // independently allowed to cancel it on deletion; that must not win this test's race.
        fixture.session.oversight.periodicObservation?.cancel()
        fixture.session.oversight.periodicObservation = nil
        let rawID = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        _ = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText(
            "periodic", session: fixture.session, dispatchID: rawID
        )
        let gate = AutoWakeCatalogAuthorityGate()
        let cleanup = registry.commitObserver
        registry.commitObserver = { sessionID, origin, fileRemoved in
            _ = await gate.requirement()
            await cleanup?(sessionID, origin, fileRemoved)
        }
        let token = try registry.beginDurableDeletion(sessionID: fixture.sessionID)
        let deletion = Task { @MainActor in await registry.didCommitDurableDeletion(token) }
        await gate.waitUntilEntered()
        // Assert the contested state, so an unrelated inventory withdrawal cannot make this pass.
        XCTAssertTrue(registry.isPermanentlyDeleted(sessionID: fixture.sessionID))
        XCTAssertEqual(host.agentSessionLinkCandidates().first { $0.domainEndpoint == endpoint }?.isClosing, true)
        XCTAssertFalse(fixture.viewModel.agentSessionLinkPromptInventoryBySessionID[fixture.sessionID]?.inventory.isEmpty ?? true)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .preparingDispatch)
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: rawID))
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: fixture.session, dispatchID: rawID)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertNil(fixture.session.oversight.periodicDeadline)
        await gate.open()
        await deletion.value
    }

    // MARK: - Periodic idle scheduling and shared dispatch ownership

    func testGlobalPauseKeepsNoticesAndAllowsManualWakeOrNormalResume() throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        for useAttention in [false, true] {
            settings.setAutomaticWakesPaused(true, commit: false)
            let fixture = try makeFixture()
            let runtime = fixture.viewModel.linkExecutionRuntime
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            defer { runtime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost) }
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            try publishLane(
                fixture,
                linkSetRevision: 1,
                queueRevision: 1,
                attentionRequests: useAttention ? [Self.attentionRequest(0)] : []
            )
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
            let retained = try XCTUnwrap(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID])
            XCTAssertTrue(retained.hasDeliverableContent)
            XCTAssertNil(fixture.session.oversight.lastOversightWakeDispatch)

            if useAttention {
                XCTAssertEqual(runtime.agentSessionLinkRequestManualWakeNow(for: endpoint), .scheduled)
                let manual = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
                XCTAssertTrue(manual.isManual)
                XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: manual.wakeID))
                runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: .autoWake(wakeID: manual.wakeID))
            } else {
                settings.setAutomaticWakesPaused(false, commit: false)
                let wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
                XCTAssertFalse(wake.isManual)
                XCTAssertEqual(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID], retained)
                XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
            }
        }
    }

    func testGlobalPauseRejectsStaleKeepAliveDeadlineAndResumesWithFreshInterval() throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        settings.setAutomaticWakesPaused(false, commit: false)
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        let (fixture, clock, endpoint) = try periodicFixture()
        let runtime = fixture.viewModel.linkExecutionRuntime
        defer { fixture.session.oversight.retirePeriodicScheduling() }
        let oldDeadline = try XCTUnwrap(fixture.session.oversight.periodicDeadline)
        let oldToken = try XCTUnwrap(fixture.session.oversight.periodicDeadlineToken)
        settings.setAutomaticWakesPaused(true, commit: false)
        XCTAssertNil(fixture.session.oversight.periodicDeadline)
        clock.advanceWithoutFiring(seconds: 1800)
        runtime.agentSessionLinkPeriodicWakeDeadline(endpoint: endpoint, token: oldToken, deadline: oldDeadline)
        runtime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertNil(fixture.session.oversight.periodicDeadline)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        settings.setAutomaticWakesPaused(false, commit: false)
        XCTAssertEqual(fixture.session.oversight.periodicDeadline, clock.instant.advanced(by: .seconds(600)))
        XCTAssertNotEqual(fixture.session.oversight.periodicDeadlineToken, oldToken)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testGlobalPausePreservesInFlightWakeAndRoutineSpacing() throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        settings.setAutomaticWakesPaused(false, commit: false)
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        let fixture = try makeFixture()
        let clock = installSnoozeClock(fixture)
        let runtime = fixture.viewModel.linkExecutionRuntime
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        try publishInventory(fixture, revision: 1)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let wake = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(try driveToPhysicalDispatch(fixture, wakeID: wake.wakeID))
        let dispatchID = AgentSessionLinkPromptDispatchID.autoWake(wakeID: wake.wakeID)
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetRoutineWakeInterval(enabled: true, seconds: 300, for: endpoint))
        settings.setAutomaticWakesPaused(true, commit: false)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: dispatchID))
        runtime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: dispatchID)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 1)
        clock.advanceWithoutFiring(seconds: 120)
        settings.setAutomaticWakesPaused(false, commit: false)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNotNil(fixture.session.oversight.snoozeDeadlineTask, "Resume defers the retained update to the original spacing boundary")
    }

    func testUnlinkedKeepAliveReachesNativeProviderWithoutCatalog() async throws {
        try await runUnlinkedKeepAlive(afterStoppedReply: false)
    }

    func testPeriodicReplyCannotCompleteAnEarlierStoppedRequest() async throws {
        try await runUnlinkedKeepAlive(afterStoppedReply: true)
    }

    func testKeepAliveProjectionDoesNotArmOrReplaceDeadlinesAcross300Chats() throws {
        let clock = AgentSessionLinkAutoWakeSnoozeTestClock()
        var total = 0
        var armed = 0
        var liveSessions: [AgentTabSession] = []
        defer { liveSessions.forEach { $0.oversight.retirePeriodicScheduling() } }
        for window in 0 ..< 35 {
            let fixture = try makeFixture(catalogReady: false, windowID: window + 100)
            let viewModel = fixture.viewModel
            let runtime = viewModel.linkExecutionRuntime
            let scope = try XCTUnwrap(runtime.scope)
            let workspaceID = try XCTUnwrap(fixture.workspaceManager.activeWorkspaceID)
            let count = window < 20 ? 9 : 8
            let sessions = Dictionary(uniqueKeysWithValues: (0 ..< count).map { index in
                let session = index == 0 ? fixture.session : AgentTabSession(tabID: UUID())
                if index != 0 {
                    session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
                }
                session.hasLoadedPersistedState = true
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
                session.oversight.snoozeClock = clock.clock
                session.oversight.periodicIdleWakeEnabled = index.isMultiple(of: 2)
                session.oversight.periodicIdleWakeAllowsStandalone = session.oversight.periodicIdleWakeEnabled
                return (session.tabID, session)
            })
            scope.replaceSessions(sessions)
            viewModel.agentSessionLinkPeriodicObserverIsLive = { $0.windowID == window + 100 }
            if window.isMultiple(of: 7) { try publishInventory(fixture, revision: 1) }
            for session in sessions.values {
                liveSessions.append(session)
                total += 1
                let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: session.tabID)
                XCTAssertEqual(viewModel.makeStatusPillsSnapshot(subject: .tab(session.tabID)).keepAlive?.endpoint, endpoint)
                XCTAssertNil(session.oversight.periodicDeadlineTask, "Projection is not an arming event")
                runtime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
                let token = session.oversight.periodicDeadlineToken
                if session.oversight.periodicIdleWakeEnabled {
                    armed += 1
                    XCTAssertNotNil(token)
                    XCTAssertNotNil(session.oversight.periodicDeadlineTask)
                } else {
                    XCTAssertNil(token)
                    XCTAssertNil(session.oversight.periodicDeadlineTask)
                }
                for _ in 0 ..< 3 {
                    _ = viewModel.makeStatusPillsSnapshot(subject: .tab(session.tabID))
                }
                XCTAssertEqual(session.oversight.periodicDeadlineToken, token)
                XCTAssertNil(session.oversight.pendingAutoWake)
            }
        }
        XCTAssertEqual(total, 300)
        XCTAssertEqual(armed, 160)
    }

    func testLegacyKeepAliveRequiresLiveOversightUntilExplicitlyEnabledForStandaloneUse() throws {
        let fixture = try makeFixture(catalogReady: false)
        let runtime = fixture.viewModel.linkExecutionRuntime
        let clock = installSnoozeClock(fixture)
        let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { $0 == endpoint }
        let session = fixture.session
        session.oversight.periodicIdleWakeEnabled = true
        session.oversight.periodicIdleWakeIntervalSeconds = 600
        defer { session.oversight.retirePeriodicScheduling() }

        runtime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertTrue(session.oversight.periodicIdleWakeRequiresOversight)
        XCTAssertNil(session.oversight.periodicDeadline, "An absent inventory cannot authorize a legacy wake")
        try publishInventory(fixture, revision: 1)
        let deadline = try XCTUnwrap(session.oversight.periodicDeadline)
        let token = try XCTUnwrap(session.oversight.periodicDeadlineToken)
        XCTAssertEqual(deadline, clock.instant.advanced(by: .seconds(600)))

        let hold = runtime.agentSessionLinkWithholdPromptInventory(for: endpoint)
        XCTAssertNil(session.oversight.periodicDeadline)
        runtime.agentSessionLinkReleasePromptInventoryHold(
            hold, for: endpoint, publishing: Self.inventory(observerSessionID: fixture.sessionID, revision: 2, targetCount: 0)
        )
        clock.advanceWithoutFiring(seconds: 600)
        runtime.agentSessionLinkPeriodicWakeDeadline(endpoint: endpoint, token: token, deadline: deadline)
        XCTAssertNil(session.oversight.periodicDeadline, "Removing the last link keeps the old setting dormant")
        XCTAssertNil(session.oversight.pendingAutoWake)
        XCTAssertTrue(runtime.setWakePolicy(.periodicIdle(.intervalSeconds(7200)), for: endpoint))
        XCTAssertTrue(session.oversight.periodicIdleWakeRequiresOversight)
        XCTAssertNil(session.oversight.periodicDeadline)

        XCTAssertTrue(runtime.setWakePolicy(.periodicIdle(.enabled(true)), for: endpoint))
        XCTAssertFalse(session.oversight.periodicIdleWakeRequiresOversight)
        XCTAssertEqual(session.oversight.periodicDeadline, clock.instant.advanced(by: .seconds(7200)))
        XCTAssertNil(session.oversight.pendingAutoWake)
    }

    func testPeriodicScheduledCancellationRedrivesPendingAttention() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture, linkSetRevision: 1, queueRevision: 1,
            targetIndices: [], laneIndices: [0], attentionRequests: [attention]
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertTrue(fixture.viewModel.agentSessionLinkSetPeriodicIdleWake(.enabled(false), for: endpoint))
        let successor = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertFalse(successor.isPeriodic)
        XCTAssertNotNil(successor.requiredAttentionOccurrence)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
    }

    func testPeriodicEarlyAdmissionRefusalRedrivesPendingAttention() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let periodic = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        let attention = Self.attentionRequest(0)
        try publishLane(
            fixture, linkSetRevision: 1, queueRevision: 1,
            targetIndices: [], laneIndices: [0], attentionRequests: [attention]
        )
        fixture.session.runState = .running
        await fixture.viewModel.linkExecutionRuntime.agentSessionLinkRunPeriodicAttempt(periodic, session: fixture.session)
        let successor = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertFalse(successor.isPeriodic)
        XCTAssertNotNil(successor.requiredAttentionOccurrence)
        XCTAssertFalse(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertEqual(fixture.session.runState, .running, "attention admission must not interrupt the active turn")
    }

    func testPeriodicRetryRetainsIndependentInputAfterOverseerMessageWithdrawal() async throws {
        let settings = GlobalSettingsStore.shared
        let previous = settings.scalarPreferences.agentMode?.automaticWakesPaused
        settings.setAutomaticWakesPaused(false, commit: false)
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = previous } }
        let (fixture, clock, observer) = try periodicFixture()
        let session = fixture.session
        defer { session.oversight.retirePeriodicScheduling() }
        let runtime = fixture.viewModel.linkExecutionRuntime
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: observer)
        let ref = Self.laneReference(0)
        let source = Self.laneTargetEndpoint(0)
        let fence = DomainAgentSessionLinkRevocationFence()
        let grant = DomainAgentSessionLinkGrant(id: ref.linkID, generation: ref.generation, observer: observer, target: source, createdAt: .distantPast, capabilities: [.poll])
        runtime.test_agentSessionLinkOverseerMessageProof = { _ in
            .init(grant: grant, fence: fence, consent: nil, now: { .distantPast })
        }
        let message = AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
            occurrence: .init(queueEpoch: Self.laneQueueEpoch, reference: ref, messageSequence: 1),
            sourceEndpoint: source, observerEndpoint: observer, queuedAt: .distantPast, body: "Withdraw before retry"
        )
        runtime.agentSessionLinkPublishPassiveStatusNotices(Self.laneSnapshot(
            observerEndpoint: observer, targetIndices: [], laneIndices: [0], overseerMessages: [message]
        ), to: observer)
        session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let id = AgentSessionLinkPromptDispatchID.codexNativeSend(UUID())
        let monitoring = runtime.agentSessionLinkDecoratedProviderText(
            AgentSessionLinkExecutionRuntime.periodicWakeMessage, session: session, dispatchID: id
        )
        let claim = try XCTUnwrap(monitoring.claim)
        XCTAssertEqual(claim.dispatchID.autoWakeID, wakeID)
        let proof = await runtime.agentSessionLinkProveProviderInput(for: session, claim: claim)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: id))
        let released = runtime.agentSessionLinkHandoffProviderInput(for: session, dispatchID: id, claim: claim, proof: proof)
        let original = try XCTUnwrap(released.claim)
        XCTAssertEqual(original.overseerMessage?.occurrence, message.occurrence)
        fence.revoke()
        XCTAssertThrowsError(try runtime.agentSessionLinkRetryPendingBaseline(
            for: session, dispatchID: .codexNativeSend(UUID()), claim: original, proof: proof
        ))
        settings.setAutomaticWakesPaused(true, commit: false)
        let retry = try runtime.agentSessionLinkRetryPendingBaseline(for: session, dispatchID: id, claim: original, proof: proof)
        XCTAssertNil(retry?.overseerMessage)
        XCTAssertNil(retry?.passive)
        session.oversight.periodicIdleWakeEnabled = false
        XCTAssertThrowsError(try runtime.agentSessionLinkRetryPendingBaseline(for: session, dispatchID: id, claim: original, proof: proof))
    }

    func testPeriodicEmptyQueueAcquiresAndAcceptsWithoutAClaimOrRoutineStamp() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let natural = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .headlessRun(runID: UUID())
        ))
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(natural)
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake?.queue)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let rawID = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        let monitoring = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText(
            AgentSessionLinkExecutionRuntime.periodicWakeMessage, session: fixture.session, dispatchID: rawID
        )
        XCTAssertNil(monitoring.claim)
        XCTAssertFalse(monitoring.mustAbortDispatch)
        XCTAssertEqual(monitoring.dispatchContext?.dispatchID.autoWakeID, wakeID)
        XCTAssertEqual(monitoring.text, AgentSessionLinkExecutionRuntime.periodicWakeMessage)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: rawID))
        XCTAssertNil(fixture.session.oversight.lastOversightWakeDispatch)
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkDispatch(session: fixture.session, context: monitoring.dispatchContext, claim: nil)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(fixture.session.items.isEmpty)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.periodicDeadline, clock.instant.advanced(by: .seconds(600)))
    }

    func testPeriodicIdleBaselineDoesNotSlideAndBusyExpiryHasNoBacklog() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let original = try XCTUnwrap(fixture.session.oversight.periodicDeadline)
        let token = try XCTUnwrap(fixture.session.oversight.periodicDeadlineToken)
        clock.advanceWithoutFiring(seconds: 300)
        fixture.session.noteMonitorObservationInputsChanged()
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.periodicDeadline, original)
        fixture.session.runState = .running
        fixture.session.runState = .completed // Both edges occur before deferred Combine delivery.
        XCTAssertNil(fixture.session.oversight.periodicDeadlineToken)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.periodicDeadline, clock.instant.advanced(by: .seconds(600)))
        clock.advanceWithoutFiring(seconds: 300)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkPeriodicWakeDeadline(endpoint: endpoint, token: token, deadline: original)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testPeriodicTombstoneRejectsLateProducerAndForeignRefusalCannotRetireIt() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let producer = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        _ = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText("periodic", session: fixture.session, dispatchID: producer)
        fixture.session.oversight.periodicIdleWakeEnabled = false
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        let foreign = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: fixture.session, dispatchID: foreign)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: producer))
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: fixture.session, dispatchID: producer)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testPeriodicAcceptanceReleasesWaitingContinuationBeforeNotificationReevaluation() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let natural = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .headlessRun(runID: UUID())
        ))
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(natural)
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let raw = AgentSessionLinkPromptDispatchID.claudeNativeSend(UUID())
        let monitoring = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText("periodic", session: fixture.session, dispatchID: raw)
        XCTAssertNil(monitoring.claim)
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: raw))
        let waiting = Task { @MainActor in
            try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID, prompt: "What next?", timeoutSeconds: 5)
        }
        for _ in 0 ..< 20 where fixture.session.instructionContinuation == nil {
            await Task.yield()
        }
        XCTAssertNotNil(fixture.session.instructionContinuation)
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.admissionBasis, .periodic)
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkDispatch(session: fixture.session, context: monitoring.dispatchContext, claim: nil)
        let notification = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        XCTAssertFalse(notification.isPeriodic)
        let response = try await waiting.value
        guard case .laneUpdateAutoWake = response.origin else { return XCTFail("notification must resume the waiting continuation") }
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertNil(fixture.session.oversight.periodicDeadlineToken)
        XCTAssertFalse(fixture.session.items.contains { $0.kind == .user })
    }

    func testPeriodicFinalizerWaitsForDelayedProducerBeforeRetiringTombstone() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let raw = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        _ = fixture.viewModel.linkExecutionRuntime.agentSessionLinkDecoratedProviderText("periodic", session: fixture.session, dispatchID: raw)
        let gate = AutoWakeCatalogAuthorityGate()
        let producer = Task { @MainActor in
            _ = await gate.requirement()
            XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: raw))
        }
        fixture.session.oversight.pendingAutoWake?.periodicProducerTask = producer
        fixture.session.oversight.pendingAutoWake?.periodicStartReturned = true
        fixture.session.oversight.periodicIdleWakeEnabled = false
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        let finalizer = Task { @MainActor in
            await fixture.viewModel.linkExecutionRuntime.agentSessionLinkAwaitPhysicalDispatchSettlement(wakeID: wakeID, endpoint: endpoint)
        }
        await gate.waitUntilEntered()
        for _ in 0 ..< 5 {
            await Task.yield()
        }
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertTrue(AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(fixture.session, raw), "lost VM must still fail closed")
        await gate.open()
        await finalizer.value
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertNil(fixture.session.oversight.periodicDeadline)
    }

    func testPeriodicACPResumeFailurePreservesIdentityAndHandoffWithoutPrompting() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let (harness, provider, responseGate, directory) = try makePeriodicACPHarness(
            fixture, holdMethod: "unused", failLoad: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = responseGate
        fixture.session.selectedAgent = .openCode
        fixture.session.providerSessionID = "missing-original-session"
        fixture.session.pendingHandoff.payload = "Preserve user handoff"
        let handoff = fixture.session.pendingHandoff
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let startup = try startPeriodicACP(fixture, harness: harness, wakeID: wakeID, endpoint: endpoint)
        await startup.value
        XCTAssertEqual(fixture.session.providerSessionID, "missing-original-session")
        XCTAssertEqual(fixture.session.pendingHandoff, handoff)
        XCTAssertTrue(provider.promptedMessages.isEmpty)
        XCTAssertEqual(harness.acceptedDispatchCount, 0)
        XCTAssertEqual(fixture.session.runState, .cancelled)
        XCTAssertNil(fixture.session.acpController)
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
    }

    func testPeriodicClaudeResumeFailureDoesNotStartFreshButUserRecoveryStillWorks() async throws {
        for (periodic, hasResources) in [(true, true), (false, true), (false, false)] {
            let (fixture, clock, endpoint) = try periodicFixture()
            if periodic { _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint) }
            else { fixture.session.oversight.retirePeriodicScheduling() }
            let controller = MonitorFakeNativeController()
            await controller.setRejectResume(true)
            let freshController = MonitorFakeNativeController()
            var creations = 0
            // The coordinator captures its concrete workspace owner during initialization.
            let manager = hasResources ? AgentSessionLinkEndpointTestSupport.makeWorkspace(
                tabID: fixture.tabID, name: "Claude resume recovery"
            ) : nil
            let workspaceID = try hasResources ? XCTUnwrap(manager?.activeWorkspaceID) : UUID()
            let host = AgentModeViewModel(
                testWindowID: -904,
                codexControllerFactory: { _, _, _, _, _, _ in fatalError("Claude recovery must not construct Codex") },
                claudeControllerFactory: { _, _, _, _ in
                    creations += 1
                    return creations == 1 ? controller : freshController
                },
                testPromptManager: manager?.promptViewModel,
                testWorkspaceManager: manager
            )
            host.test_setCurrentTabIDOverride(fixture.tabID)
            defer { withExtendedLifetime(manager) {} }
            let session = host.session(for: fixture.tabID)
            session.hasLoadedPersistedState = true
            session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: UUID(), workspaceID: workspaceID))
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            XCTAssertNil(session.operationAdmissionFailureMessage)
            session.oversight.pendingAutoWake = fixture.session.oversight.pendingAutoWake
            session.selectedAgent = .claudeCode
            session.providerSessionID = "missing-original-session"
            session.items.append(.init(kind: .user, text: "Preserve this recovery history"))
            let coordinator = host.claudeCoordinator
            let runID = UUID()
            session.installRunID(runID)
            let ownership = session.beginRunAttempt(source: "test.periodic.resume")
            let result = await coordinator.test_ensureClaudeNativeSession(
                session: session, intent: .runAttempt(ownership: ownership, runID: runID)
            )
            let originalAttempts = await controller.startOrResumeExistingSessionIDs
            let freshAttempts = await freshController.startOrResumeExistingSessionIDs
            let attempts = originalAttempts + freshAttempts
            if periodic {
                guard case .failed = result else { return XCTFail("periodic resume must fail closed: \(result)") }
                XCTAssertEqual(attempts, ["missing-original-session"])
                XCTAssertEqual(creations, 1)
                XCTAssertEqual(session.providerSessionID, "missing-original-session")
            } else if !hasResources {
                XCTAssertEqual(result, .superseded, "A bound-looking session without its workspace is not recovery admission")
                XCTAssertEqual(attempts, ["missing-original-session"])
                XCTAssertEqual(creations, 1)
                XCTAssertNil(session.pendingHandoff.payload)
                let messages = await freshController.sentMessages
                XCTAssertTrue(messages.isEmpty, "Missing resources must not start or replay into a fresh provider")
            } else {
                XCTAssertEqual(result, .ready)
                XCTAssertEqual(attempts, ["missing-original-session", nil])
                XCTAssertEqual(creations, 2)
                let sent = await coordinator.test_sendClaudeNativeMessage(
                    session: session, text: "Continue", attachments: [],
                    intent: .runAttempt(ownership: ownership, runID: runID),
                    allowsCatalogRouteControllerRecovery: false
                )
                XCTAssertEqual(sent, .sent)
                let messages = await freshController.sentMessages
                XCTAssertEqual(messages.count, 1)
                XCTAssertTrue(try XCTUnwrap(messages.first).contains("<forked_session"))
                XCTAssertTrue(try XCTUnwrap(messages.first).contains("Preserve this recovery history"))
            }
            await controller.shutdown()
            await freshController.shutdown()
            await host.test_retireAndCancelFixture()
        }
    }

    func testPeriodicACPCancelledStartupLatchesLateProducerAndPreservesHandoff() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let factoryGate = AutoWakeCatalogAuthorityGate()
        let (harness, provider, responseGate, directory) = try makePeriodicACPHarness(
            fixture, holdMethod: "session/new", factoryGate: factoryGate
        )
        defer {
            responseGate.release()
            try? FileManager.default.removeItem(at: directory)
        }
        fixture.session.pendingHandoff.payload = "User handoff must remain untouched"
        let handoff = fixture.session.pendingHandoff
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let startup = try startPeriodicACP(fixture, harness: harness, wakeID: wakeID, endpoint: endpoint)
        await factoryGate.waitUntilEntered()
        XCTAssertNil(fixture.session.agentTask, "ACP startup is suspended before producer installation")
        fixture.session.oversight.periodicIdleWakeEnabled = false
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        await factoryGate.open()
        try await responseGate.waitUntilEntered()
        try await AsyncTestWait.waitUntil("ACP startup to return while its producer remains gated") {
            await MainActor.run { fixture.session.oversight.pendingAutoWake?.periodicStartReturned == true }
        }
        XCTAssertNotNil(
            fixture.session.oversight.pendingAutoWake?.periodicProducerTask,
            "the exact composer owner must latch a producer installed after cancellation"
        )
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .cancelledBeforeDispatch)
        XCTAssertEqual(fixture.session.pendingHandoff, handoff)
        XCTAssertTrue(provider.promptedMessages.isEmpty)
        responseGate.release()
        await startup.value
        await fixture.session.agentTask?.value
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertTrue(provider.promptedMessages.isEmpty, "disabled periodic text must never reach controller.prompt")
        XCTAssertEqual(harness.acceptedDispatchCount, 0)
        XCTAssertEqual(fixture.session.pendingHandoff, handoff)
        await fixture.session.acpController?.shutdown()
    }

    func testPeriodicACPInstructionWaitDeliversAttentionBeforePromptResponse() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let (harness, provider, responseGate, directory) = try makePeriodicACPHarness(fixture, holdMethod: "session/prompt")
        defer {
            responseGate.release()
            try? FileManager.default.removeItem(at: directory)
        }
        // Consume membership first: this periodic physical call has genuinely no optional claim.
        let membership = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .headlessRun(runID: UUID())
        ))
        fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(membership)
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let startup = try startPeriodicACP(fixture, harness: harness, wakeID: wakeID, endpoint: endpoint)
        try await responseGate.waitUntilEntered()
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .dispatching)
        XCTAssertEqual(
            fixture.session.oversight.pendingAutoWake?.periodicProducerDispatchID,
            try .acpPromptTurn(runAttemptID: XCTUnwrap(fixture.session.activeRunAttemptID))
        )
        XCTAssertEqual(harness.acceptedDispatchCount, 0, "ACP callback cannot run until the held prompt response returns")
        // Attention arrives before the wait is installed, exercising the existing reevaluation debt.
        try publishLane(
            fixture,
            linkSetRevision: 1,
            queueRevision: 1,
            targetIndices: [],
            laneIndices: [0],
            attentionRequests: [Self.attentionRequest(0)]
        )
        XCTAssertTrue(fixture.session.oversight.autoWakeReevaluationOwed)
        XCTAssertFalse(fixture.session.oversight.autoWakeOnUpdates, "attention must not depend on routine wake selection")
        let waiting = Task { @MainActor in
            try await fixture.viewModel.waitForNextUserInstruction(tabID: fixture.tabID, prompt: "What next?", timeoutSeconds: 5)
        }
        let response = try await waiting.value
        XCTAssertFalse(response.timedOut)
        guard case .laneUpdateAutoWake = response.origin else {
            responseGate.release()
            await fixture.session.agentTask?.value
            await fixture.session.acpController?.shutdown()
            return XCTFail("exact attention must resume the ordinary wait before ACP completes")
        }
        XCTAssertEqual(harness.acceptedDispatchCount, 0, "yielding the execution slot must not manufacture an acceptance receipt")
        XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        XCTAssertFalse(fixture.session.items.contains { $0.kind == .user })
        XCTAssertEqual(provider.promptedMessages.count, 1, "attention resumes the existing run, not another ACP prompt")
        try MonitorSupplementAssertions.assertCarriesNoSupplement(XCTUnwrap(provider.promptedMessages.first).userMessage)
        responseGate.release()
        await fixture.session.agentTask?.value
        await startup.value
        XCTAssertEqual(harness.acceptedDispatchCount, 1, "the original transport callback still settles after its response")
        XCTAssertTrue(harness.acceptedClaims.isEmpty, "the original periodic turn was claimless")
        await fixture.session.acpController?.shutdown()
    }

    func testPeriodicACPContinuationReleaseRejectsUnacquiredCancelledAndForeignRuns() async throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let wakeID = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        let runAttemptID = fixture.session.beginRunAttempt(source: "test.periodic.acp.wait-fences").attemptID
        let raw = AgentSessionLinkPromptDispatchID.acpPromptTurn(runAttemptID: runAttemptID)
        var acquired = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        acquired.phase = .dispatching
        acquired.physicalOutcome = .ambiguous
        acquired.periodicProducerDispatchID = raw
        fixture.session.runState = .waitingForUser
        let _: UserInstructionResponse = try await withCheckedThrowingContinuation { continuation in
            installInstructionWaitForTest(session: fixture.session, runtime: fixture.viewModel.linkExecutionRuntime, continuation: continuation)
            for phase: AgentSessionLinkAutoWakeAttempt.Phase in [.preparingDispatch, .cancelledBeforeDispatch, .dispatching] {
                var attempt = acquired
                attempt.phase = phase
                if phase == .dispatching { attempt.physicalOutcome = .notAttempted }
                fixture.session.oversight.pendingAutoWake = attempt
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkReleasePeriodicACPContinuationSlot(for: fixture.session)
                XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
            }
            for foreign: AgentSessionLinkPromptDispatchID in [.acpPromptTurn(runAttemptID: UUID()), .acpActiveSteering(batchID: runAttemptID)] {
                var attempt = acquired
                attempt.periodicProducerDispatchID = foreign
                fixture.session.oversight.pendingAutoWake = attempt
                fixture.viewModel.linkExecutionRuntime.agentSessionLinkReleasePeriodicACPContinuationSlot(for: fixture.session)
                XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID)
            }
            fixture.session.oversight.pendingAutoWake = acquired
            fixture.session.codexHookGateAttemptToken = UUID()
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkReleasePeriodicACPContinuationSlot(for: fixture.session)
            XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.wakeID, wakeID, "a hook approval is not an ordinary wait")
            fixture.session.instructionWait = nil

            fixture.session.codexHookGateAttemptToken = nil
            continuation.resume(returning: UserInstructionResponse(text: nil, timedOut: false, elapsedSeconds: 0))
        }
        fixture.session.oversight.pendingAutoWake = nil
    }

    func testPeriodicCanCarrySuspensionNoticeWithoutLaneData() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        let runtime = fixture.viewModel.linkExecutionRuntime
        let original = try XCTUnwrap(runtime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .headlessRun(runID: UUID())
        ))
        runtime.acceptAgentSessionLinkPromptClaim(original)
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        fixture.session.isMCPOriginated = true
        let raw = AgentSessionLinkPromptDispatchID.headlessRun(runID: UUID())
        let closing = runtime.agentSessionLinkDecoratedProviderText("periodic", session: fixture.session, dispatchID: raw)
        let claim = try XCTUnwrap(closing.claim)
        XCTAssertEqual(claim.membership?.kind, .suspension)
        XCTAssertFalse(claim.hasLinks)
        XCTAssertNil(claim.passive)
        XCTAssertTrue(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: raw))
    }

    func testPeriodicDoesNotRequireInventoryButRetirementFailsClosed() throws {
        let (fixture, clock, endpoint) = try periodicFixture()
        _ = try reservePeriodic(fixture, clock: clock, endpoint: endpoint)
        fixture.session.oversight.pendingAutoWake?.phase = .preparingDispatch
        let raw = AgentSessionLinkPromptDispatchID.codexFallback(queueID: UUID())
        let runtime = fixture.viewModel.linkExecutionRuntime
        let reserved = runtime.agentSessionLinkDecoratedProviderText("periodic", session: fixture.session, dispatchID: raw)
        XCTAssertNotNil(reserved.claim)
        _ = runtime.agentSessionLinkWithholdPromptInventory(for: endpoint)
        XCTAssertEqual(fixture.session.oversight.pendingAutoWake?.phase, .preparingDispatch)
        XCTAssertTrue(runtime.agentSessionLinkPeriodicWakeIsEligible(fixture.session, endpoint: endpoint))
        XCTAssertFalse(
            runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: raw),
            "Withdrawn inventory must not release an already-reserved periodic supplement"
        )
        XCTAssertTrue(runtime.agentSessionLinkPromptClaimOutcome(for: fixture.session, dispatchID: raw).mustAbortDispatch)
        fixture.viewModel.agentSessionLinkPeriodicObserverIsLive = { _ in false }
        XCTAssertFalse(runtime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: raw))
        XCTAssertFalse(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPeriodicWakeIsEligible(fixture.session, endpoint: endpoint))
    }
}

extension AgentSessionLinkAutoWakeTests {
    func reservePendingWake(_ fixture: Fixture) throws -> AgentSessionLinkOutboundPromptClaim {
        let reserved = try XCTUnwrap(fixture.session.oversight.pendingAutoWake)
        reserved.task?.cancel()
        let claim = try XCTUnwrap(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPromptClaim(
            for: fixture.session, dispatchID: .autoWake(wakeID: reserved.wakeID)
        ))
        XCTAssertNotNil(fixture.viewModel.linkExecutionRuntime.agentSessionLinkPrepareAutoWakeDispatch(
            wakeID: reserved.wakeID, endpoint: reserved.observerEndpoint
        ))
        return claim
    }

    func testLateW1AcceptanceCannotClearSameFingerprintW2StopOrFailure() throws {
        for stop in [false, true] {
            let fixture = try makeFixture(fenceProviderLaunch: true)
            try publishInventory(fixture, revision: 1)
            fixture.session.oversight.autoWakeOnUpdates = true
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            let first = try reservePendingWake(fixture)
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: first.dispatchID))
            fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: first.dispatchID)
            let endpoint = try AgentSessionLinkEndpointTestSupport.endpoint(fixture.viewModel, tabID: fixture.tabID)
            XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(false, for: endpoint))
            XCTAssertTrue(fixture.viewModel.agentSessionLinkSetAutoWakeOnUpdatesEnabled(true, for: endpoint))
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            let second = try reservePendingWake(fixture)
            XCTAssertNotEqual(first.dispatchID, second.dispatchID)
            XCTAssertEqual(first.passiveQueue, second.passiveQueue)
            XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: second.dispatchID))
            if stop { fixture.viewModel.linkExecutionRuntime.agentSessionLinkRetractAutoWakeForUserStop(fixture.session) }
            else { fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: second.dispatchID) }
            let suppression = try XCTUnwrap(fixture.session.oversight.suppressedWakeFingerprint)
            fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(first)
            XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, suppression)
            XCTAssertTrue(try fixture.session.liveItemIDs.contains(XCTUnwrap(first.dispatchID.autoWakeID)))
            if stop { fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: second.dispatchID) }
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 2)
            XCTAssertNil(fixture.session.oversight.pendingAutoWake, "same failed shape must not call again")
            fixture.viewModel.linkExecutionRuntime.acceptAgentSessionLinkPromptClaim(second)
            XCTAssertNil(fixture.session.oversight.suppressedWakeFingerprint, "only W2 can clear its slot")
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 3, edgeSequenceOffset: 10)
            XCTAssertNotNil(fixture.session.oversight.pendingAutoWake, "genuinely new edge remains admissible")
        }
    }

    private func installNativeWakeRoute(_ fixture: Fixture) throws {
        let token = try XCTUnwrap(publishCatalogProjection(fixture, revision: 2, hasAgentSessionLink: true).routeToken)
        fixture.viewModel.test_agentSessionLinkHasActiveOutboundLink = { _ in true }
        fixture.viewModel.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { _, _, _ in token }
        fixture.viewModel.test_agentSessionLinkCurrentRunCatalogRouteToken = { [expected = fixture.tabID] value, tabID in value == token && tabID == expected }
    }

    func testPersistentNativeFailureKeepsQueueAndIntervalAndHardGatesWithoutNewBackoff() async throws {
        let fixture = try makeFixture()
        fixture.session.selectedAgent = .claudeCode
        try installNativeWakeRoute(fixture)
        let clock = installSnoozeClock(fixture)
        fixture.session.oversight.routineWakeIntervalEnabled = true
        fixture.session.oversight.routineWakeIntervalSeconds = 300
        fixture.session.oversight.autoWakeOnUpdates = true
        try publishInventory(fixture, revision: 1)
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
        let claim = try reservePendingWake(fixture)
        let owner = fixture.session.beginRunAttempt(source: "test.failedWake")
        fixture.session.runState = .running
        XCTAssertTrue(fixture.viewModel.linkExecutionRuntime.agentSessionLinkAcquirePhysicalDispatch(for: fixture.session, dispatchID: claim.dispatchID))
        await fixture.nativeController.setFailSendAfterRecord(true)
        let intent = try ClaudeNativeSessionIntent.runAttempt(ownership: owner, runID: XCTUnwrap(fixture.session.runID))
        _ = await fixture.viewModel.test_claudeCoordinator.test_sendClaudeNativeMessage(session: fixture.session, text: "", attachments: [], intent: intent, allowsCatalogRouteControllerRecovery: false)
        let sendsAfterFailure = await fixture.nativeController.sentMessages.count
        XCTAssertGreaterThan(sendsAfterFailure, 0)
        let suppressed = try XCTUnwrap(fixture.session.oversight.suppressedWakeFingerprint)
        fixture.session.runState = .completed
        for _ in 0 ..< 100 {
            clock.advanceWithoutFiring(seconds: 6)
            try publishLane(fixture, linkSetRevision: 1, queueRevision: 1)
            XCTAssertNil(fixture.session.oversight.pendingAutoWake)
        }
        let afterTicks = await fixture.nativeController.sentMessages.count
        XCTAssertEqual(afterTicks, sendsAfterFailure)
        XCTAssertEqual(fixture.session.oversight.suppressedWakeFingerprint, suppressed)
        XCTAssertFalse(try XCTUnwrap(fixture.viewModel.agentSessionLinkPassiveNoticesBySessionID[fixture.sessionID]).entries.isEmpty, "Failure pays nothing and expiry does not erase queued work")
        fixture.session.isPreparingInitialWorktree = true
        try publishLane(fixture, linkSetRevision: 1, queueRevision: 2, edgeSequenceOffset: 1, metadataSequenceOffset: 1)
        try await AsyncTestWait.waitUntil("new edge waits on the existing hard readiness gate") {
            fixture.session.oversight.pendingAutoWake?.phase == .awaitingSettlement
        }
        let sendsWhileHardBlocked = await fixture.nativeController.sentMessages.count
        XCTAssertEqual(sendsWhileHardBlocked, sendsAfterFailure)
        fixture.session.oversight.pendingAutoWake?.task?.cancel()
        fixture.session.isPreparingInitialWorktree = false
        let successor = try reservePendingWake(fixture)
        XCTAssertNotEqual(successor.dispatchID, claim.dispatchID)
        XCTAssertEqual(fixture.session.oversight.routineWakeIntervalSeconds, 300)
        fixture.viewModel.linkExecutionRuntime.agentSessionLinkRecordPhysicalDispatchFailure(for: fixture.session, dispatchID: successor.dispatchID)
    }

    func testSameValuedAuthoritativeQueueStillRedrivesObserverReadinessAfterHardGate() async throws {
        let observer = try makeFixture()
        observer.session.selectedAgent = .claudeCode
        try installNativeWakeRoute(observer)
        let target = try makeFixture(fenceProviderLaunch: true, windowID: 2)
        let host = LiveWindowEndpointHost()
        host.register(observer.viewModel, windowID: 1)
        host.register(target.viewModel, windowID: 2)
        let authority = DomainAgentSessionLinkAuthority(identity: DomainRuntimeIdentity(runtimeID: UUID(), lifecycleGeneration: 1, processID: 1, mode: .app, createdAt: .distantPast))
        let bridge = AgentSessionLinkRuntimeBridge(authority: authority, host: host, toolAdvertisementInvalidator: { _ in })
        guard case .added = await bridge.addMonitorLink(observerSessionID: observer.sessionID, rawTargetSessionID: target.sessionID.uuidString) else { return XCTFail("readiness grant failed") }
        var targetSamples: [AgentSessionLinkPassiveStatusNotices.Sample] = []
        bridge.test_onPassiveSample = { sample in
            if sample.targetSessionID == target.sessionID { targetSamples.append(sample) }
        }
        await bridge.test_settleTargetPublications()
        await bridge.test_refreshStatus(sessionIDs: [observer.sessionID])
        XCTAssertEqual(targetSamples.last?.status, .idle)
        observer.session.oversight.autoWakeOnUpdates = true
        observer.session.isPreparingInitialWorktree = true
        // Publish both edges explicitly. A run completed between idle samples creates no debt.
        target.session.runState = .running
        bridge.publishTargetSnapshot(forTargetSession: target.sessionID)
        await bridge.test_settleTargetPublications()
        await bridge.test_refreshStatus(sessionIDs: [observer.sessionID])
        XCTAssertEqual(targetSamples.last?.status, .running)
        target.session.runState = .completed
        bridge.publishTargetSnapshot(forTargetSession: target.sessionID)
        await bridge.test_settleTargetPublications()
        await bridge.test_refreshStatus(sessionIDs: [observer.sessionID])
        XCTAssertEqual(targetSamples.last?.status, .idle)
        let owed = try XCTUnwrap(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID])
        XCTAssertTrue(owed.entries.contains(where: \.isRoutineWakeEligible))
        try await AsyncTestWait.waitUntil("owned readiness waiter is subscribed") {
            observer.session.oversight.pendingAutoWake?.phase == .awaitingSettlement
        }
        let reserved = try XCTUnwrap(observer.session.oversight.pendingAutoWake)
        let beforeReady = await observer.nativeController.sentMessages.count
        XCTAssertEqual(beforeReady, 0)
        var starts = [UUID]()
        observer.viewModel.test_beforeRoutineIdleFollowUpStart = { session, id in
            XCTAssertEqual(session.oversight.pendingAutoWake?.phase, .preparingDispatch)
            starts.append(id)
            return false
        }
        // Reconcile while the gate is still closed, then let the readiness change wake the owner.
        await bridge.test_refreshStatus(sessionIDs: [observer.sessionID])
        XCTAssertEqual(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID], owed)
        XCTAssertEqual(observer.session.oversight.pendingAutoWake?.wakeID, reserved.wakeID)
        XCTAssertTrue(starts.isEmpty)
        observer.session.isPreparingInitialWorktree = false
        try await AsyncTestWait.waitUntil("the unchanged queue admits provider preparation") { !starts.isEmpty }
        await reserved.task?.value
        XCTAssertEqual(starts, [reserved.wakeID])
        XCTAssertEqual(observer.viewModel.agentSessionLinkPassiveNoticesBySessionID[observer.sessionID], owed)
    }
}
