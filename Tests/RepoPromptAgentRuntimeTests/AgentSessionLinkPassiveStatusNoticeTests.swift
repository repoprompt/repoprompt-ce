import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentSessionLinkPassiveStatusNoticeTests: XCTestCase {
    private typealias Reducer = AgentSessionLinkPassiveStatusNotices
    private typealias Status = Reducer.Status

    func testWaitEvidenceDoesNotBecomeQuietProofOrObservationIdentity() {
        let plain = sample(0, status: .waiting, runFacts: .init(settledThrough: 8, ordinaryThrough: 7))
        var decorated = sample(0, status: .waiting, runFacts: .init(settledThrough: 8, ordinaryThrough: 7, supplementalNeedsUser: true))
        decorated.hasPendingInteraction = true
        XCTAssertEqual(decorated.supplementalNeedsUser, true)
        XCTAssertEqual(decorated.runFacts, plain.runFacts)
        XCTAssertNil(decorated.runFacts?.supplementalNeedsUser)
        XCTAssertEqual(decorated, plain)
        XCTAssertEqual(Set([decorated, plain]).count, 1)
        XCTAssertNil(AgentRunQuietFacts(settledThrough: 0, ordinaryThrough: 1, supplementalNeedsUser: true))
    }

    func testNeedsUserEpisodesBaselineRetireAndRearmWithoutStatusDebt() throws {
        for supplementary in [false, true] {
            func observed(_ active: Bool, name: String? = nil) -> Reducer.Sample {
                var value = sample(0, name: name, status: .waiting, runFacts: supplementary ? .init(settledThrough: 0, ordinaryThrough: 0, supplementalNeedsUser: active) : nil)
                value.hasPendingInteraction = !supplementary && active
                return value
            }
            var reducer = makeReducer()
            reducer.enable(samples: [observed(true)], linkSetRevision: 1)
            XCTAssertTrue(reducer.snapshot.attentionRequests.isEmpty)
            reducer.reconcile(samples: [observed(false)], linkSetRevision: 1, deliverable: true)
            let at = Date(timeIntervalSince1970: 50)
            reducer.reconcile(samples: [observed(true)], linkSetRevision: 1, deliverable: true, observedAt: at)
            let first = reducer.snapshot
            let request = try XCTUnwrap(first.attentionRequests.first)
            XCTAssertEqual(request.reason, .needsUser)
            XCTAssertEqual(request.requestedAt, at)
            reducer.reconcile(samples: [observed(true, name: "Refreshed")], linkSetRevision: 1, deliverable: true, observedAt: at.addingTimeInterval(10))
            let refreshed = try XCTUnwrap(reducer.snapshot.attentionRequests.first)
            XCTAssertEqual(refreshed.reason, .needsUser)
            XCTAssertEqual(refreshed.occurrence, request.occurrence)
            XCTAssertEqual(refreshed.requestedAt, at)
            XCTAssertEqual(refreshed.observedAt, at.addingTimeInterval(10))
            XCTAssertEqual(first.wakeEligibilityFingerprint, reducer.snapshot.wakeEligibilityFingerprint)
            reducer.apply(.init(snapshot: first))
            reducer.reconcile(samples: [observed(true)], linkSetRevision: 1, deliverable: true)
            XCTAssertTrue(reducer.snapshot.attentionRequests.isEmpty, "acceptance cannot recreate the same episode")
            reducer.reconcile(samples: [observed(false)], linkSetRevision: 1, deliverable: true)
            reducer.reconcile(samples: [observed(true)], linkSetRevision: 1, deliverable: true)
            let successor = try XCTUnwrap(reducer.snapshot.attentionRequests.first)
            XCTAssertNotEqual(successor.occurrence, request.occurrence)
            reducer.apply(.init(snapshot: first))
            XCTAssertEqual(reducer.snapshot.attentionRequests.map(\.occurrence), [successor.occurrence])
            reducer.reconcile(samples: [observed(false)], linkSetRevision: 1, deliverable: true)
            XCTAssertTrue(reducer.snapshot.attentionRequests.isEmpty, "wait exit retires the derived occurrence")
            XCTAssertTrue(reducer.snapshot.entries.isEmpty, "same-status evidence must never create ordinary debt")
            XCTAssertEqual(reducer.snapshot.unacknowledgedOverflowCount, 0)
        }
    }

    func testNeedsUserUnionAndUnknownRecoveryDoNotInventEpisodes() {
        func observed(_ pending: Bool, _ supplementary: Bool?) -> Reducer.Sample {
            var value = sample(0, status: .waiting, runFacts: supplementary.flatMap { .init(settledThrough: 0, ordinaryThrough: 0, supplementalNeedsUser: $0) })
            value.hasPendingInteraction = pending
            return value
        }
        var reducer = makeReducer()
        reducer.enable(samples: [observed(false, nil)], linkSetRevision: 1)
        reducer.reconcile(samples: [observed(false, true)], linkSetRevision: 1, deliverable: true)
        XCTAssertTrue(reducer.snapshot.attentionRequests.isEmpty, "unknown-to-true supplementary evidence baselines")
        reducer.reconcile(samples: [observed(false, false)], linkSetRevision: 1, deliverable: true)
        reducer.reconcile(samples: [observed(false, true)], linkSetRevision: 1, deliverable: true)
        let occurrence = reducer.snapshot.attentionRequests.first?.occurrence
        reducer.reconcile(samples: [observed(true, false)], linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(reducer.snapshot.attentionRequests.first?.occurrence, occurrence, "switching wait source without a gap is one episode")
        reducer.reconcile(samples: [observed(false, nil)], linkSetRevision: 1, deliverable: true)
        XCTAssertTrue(reducer.snapshot.attentionRequests.isEmpty)
        reducer.reconcile(samples: [observed(true, nil)], linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(reducer.snapshot.attentionRequests.count, 1, "public pending presence works without private facts")
        var unavailable = sample(0, status: .unavailable, runFacts: .init(settledThrough: 0, ordinaryThrough: 0, supplementalNeedsUser: true))
        unavailable.hasPendingInteraction = true
        reducer.reconcile(samples: [unavailable], linkSetRevision: 1, deliverable: true)
        reducer.reconcile(samples: [observed(true, true)], linkSetRevision: 1, deliverable: true)
        XCTAssertTrue(reducer.snapshot.attentionRequests.isEmpty, "unavailable recovery baselines even positive public evidence")
    }

    func testNeedsUserFirstWinsCollisionsAndReceiptsStayIndependentFromStatus() {
        var active = sample(0, status: .waiting)
        active.hasPendingInteraction = true
        for explicitFirst in [false, true] {
            var reducer = makeReducer()
            reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
            if explicitFirst { XCTAssertEqual(requestAttention(0, reducer: &reducer), .accepted) }
            reducer.reconcile(samples: [active], linkSetRevision: 1, deliverable: true)
            let original = reducer.snapshot
            XCTAssertEqual(original.attentionRequests.first?.reason, explicitFirst ? .requestedAttention : .needsUser)
            XCTAssertEqual(requestAttention(0, reducer: &reducer), .accepted)
            XCTAssertEqual(reducer.snapshot.attentionRequests, original.attentionRequests)
            reducer.apply(.init(snapshot: original, deliveredAttentionRequests: []))
            XCTAssertTrue(reducer.snapshot.entries.isEmpty)
            XCTAssertEqual(reducer.snapshot.attentionRequests, original.attentionRequests, "a status receipt cannot pay attention")
            reducer.reconcile(samples: [sample(0, status: .waiting)], linkSetRevision: 1, deliverable: true)
            XCTAssertEqual(reducer.snapshot.attentionRequests.count, explicitFirst ? 1 : 0)
        }
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        reducer.reconcile(samples: [active], linkSetRevision: 1, deliverable: true)
        let both = reducer.snapshot
        reducer.apply(.init(snapshot: both, deliveredEntries: []))
        XCTAssertTrue(reducer.snapshot.attentionRequests.isEmpty)
        XCTAssertEqual(reducer.snapshot.entries, both.entries, "an attention receipt cannot pay status")
    }

    func testNeedsUserCapacityMissDoesNotReplayAndRetirementFreesSlotsBeforeEntry() {
        func observed(_ active: Set<Int>) -> [Reducer.Sample] {
            (0 ... 16).map { index in
                var value = sample(index, status: .waiting)
                value.hasPendingInteraction = active.contains(index)
                return value
            }
        }
        var reducer = makeReducer()
        reducer.enable(samples: observed([]), linkSetRevision: 1)
        for index in 0 ..< 16 {
            XCTAssertEqual(requestAttention(index, reducer: &reducer), .accepted)
        }
        reducer.reconcile(samples: observed([16]), linkSetRevision: 1, deliverable: true)
        let full = reducer.snapshot
        XCTAssertEqual(full.attentionRequests.count, 16)
        reducer.apply(.init(snapshot: full, deliveredEntries: [], deliveredAttentionRequests: [full.attentionRequests[0]]))
        reducer.reconcile(samples: observed([16]), linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(reducer.snapshot.attentionRequests.count, 15, "free space does not retry a missed episode")
        reducer.reconcile(samples: observed([]), linkSetRevision: 1, deliverable: true)
        reducer.reconcile(samples: observed([16]), linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(reducer.snapshot.attentionRequests.count, 16)
        var derived = makeReducer()
        derived.enable(samples: observed([]), linkSetRevision: 1)
        derived.reconcile(samples: observed(Set(1 ... 16)), linkSetRevision: 1, deliverable: true)
        derived.reconcile(samples: observed(Set(0 ... 15)), linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(derived.snapshot.attentionRequests.count, 16)
        XCTAssertTrue(derived.snapshot.attentionRequests.contains { $0.reference == sample(0, status: .waiting).reference })
        XCTAssertEqual(derived.snapshot.unacknowledgedOverflowCount, 0)
        for entering in [0, 16] {
            let exiting = 16 - entering
            var lifecycle = makeReducer()
            lifecycle.enable(samples: observed([]), linkSetRevision: 1)
            for index in 0 ... 16 where index != entering {
                XCTAssertEqual(requestAttention(index, reducer: &lifecycle), .accepted)
            }
            let samples = observed([entering]).map { value in
                value.reference == sample(exiting, status: .waiting).reference ? sample(exiting, status: .unavailable) : value
            }
            lifecycle.reconcile(samples: samples, linkSetRevision: 1, deliverable: true)
            XCTAssertEqual(lifecycle.snapshot.attentionRequests.count, 16)
            XCTAssertEqual(lifecycle.snapshot.attentionRequests.first { $0.reference == sample(entering, status: .waiting).reference }?.reason, .needsUser)
            XCTAssertFalse(lifecycle.snapshot.attentionRequests.contains { $0.reference == sample(exiting, status: .waiting).reference })
        }
    }

    func testEveryLiveStatusEdgeHasTheSpecifiedDeterministicEffect() {
        struct Case {
            let from: Status
            let to: Status
            let expectedTransition: (Status, Status)?
        }

        let cases: [Case] = [
            Case(from: .idle, to: .idle, expectedTransition: nil),
            Case(from: .idle, to: .running, expectedTransition: nil),
            Case(from: .idle, to: .waiting, expectedTransition: (.idle, .waiting)),
            Case(from: .running, to: .idle, expectedTransition: (.running, .idle)),
            Case(from: .running, to: .running, expectedTransition: nil),
            Case(from: .running, to: .waiting, expectedTransition: (.running, .waiting)),
            Case(from: .waiting, to: .idle, expectedTransition: (.waiting, .idle)),
            Case(from: .waiting, to: .running, expectedTransition: nil),
            Case(from: .waiting, to: .waiting, expectedTransition: nil)
        ]

        for testCase in cases {
            var reducer = makeReducer()
            reducer.enable(samples: [sample(0, status: testCase.from)], linkSetRevision: 1)
            let baselineRevision = reducer.snapshot.queueRevision

            reducer.reconcile(
                samples: [sample(0, status: testCase.to)],
                linkSetRevision: 1,
                deliverable: true
            )

            let entries = reducer.snapshot.entries
            if let expected = testCase.expectedTransition {
                XCTAssertEqual(entries.count, 1, "\(testCase.from) -> \(testCase.to)")
                XCTAssertEqual(entries.first?.fromStatus, expected.0)
                XCTAssertEqual(entries.first?.toStatus, expected.1)
                XCTAssertGreaterThan(reducer.snapshot.queueRevision, baselineRevision)
            } else {
                XCTAssertTrue(entries.isEmpty, "\(testCase.from) -> \(testCase.to)")
                if testCase.from == testCase.to {
                    XCTAssertEqual(reducer.snapshot.queueRevision, baselineRevision)
                } else {
                    XCTAssertGreaterThan(reducer.snapshot.queueRevision, baselineRevision)
                }
            }
        }
    }

    func testEnableAndNewLinkAppearanceBaselineSilentlyAndNormalizeCapturedName() {
        var reducer = makeReducer()
        reducer.enable(
            samples: [sample(0, name: "  Build\n\tAPI  ", status: .running)],
            linkSetRevision: 1
        )
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)

        reducer.reconcile(
            samples: [
                sample(0, name: "ignored metadata change", status: .running),
                sample(1, status: .waiting)
            ],
            linkSetRevision: 2,
            deliverable: true
        )
        XCTAssertTrue(reducer.snapshot.entries.isEmpty, "A newly appearing link is a baseline")

        reducer.reconcile(
            samples: [
                sample(0, name: "  Build\n\tAPI  ", status: .idle),
                sample(1, status: .waiting)
            ],
            linkSetRevision: 2,
            deliverable: true
        )
        let entry = tryUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(entry.fromStatus, .running)
        XCTAssertEqual(entry.toStatus, .idle)
        XCTAssertFalse(entry.displayName?.contains("\n") ?? true)
        XCTAssertLessThanOrEqual(entry.displayName?.utf8.count ?? .max, 120)
    }

    /// Coalescing is first-to-final, not last-edge-wins.
    ///
    /// The delivered entry answers "what happened to this session since you last heard about it?",
    /// so the origin of the pending interval outlives every intermediate edge and the net transition
    /// is what decides whether the interval is worth reporting at all.
    func testCoalescingKeepsTheFirstToFinalEdgeAndDropsNetReversions() {
        // idle -> waiting -> idle is a round trip. There is nothing to tell the observer.
        var idleReducer = makeReducer()
        idleReducer.enable(samples: [sample(0, status: .idle)], linkSetRevision: 1)
        idleReducer.reconcile(samples: [sample(0, status: .waiting)], linkSetRevision: 1, deliverable: true)
        idleReducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(idleReducer.snapshot.entries.map(transition), [])

        // running -> waiting -> idle must not lose the fact that the target had been working.
        var runningReducer = makeReducer()
        runningReducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        runningReducer.reconcile(samples: [sample(0, status: .waiting)], linkSetRevision: 1, deliverable: true)
        runningReducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(runningReducer.snapshot.entries.map(transition), ["running->idle"])

        // idle -> waiting -> running nets to a transition that was never worth a turn.
        var runningEndReducer = makeReducer()
        runningEndReducer.enable(samples: [sample(0, status: .idle)], linkSetRevision: 1)
        runningEndReducer.reconcile(samples: [sample(0, status: .waiting)], linkSetRevision: 1, deliverable: true)
        runningEndReducer.reconcile(samples: [sample(0, status: .running)], linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(runningEndReducer.snapshot.entries.map(transition), [])
    }

    /// A same-status metadata refresh keeps the edge identity, updates the sample timestamp, and
    /// advances the sequence so a receipt rendered before the refresh can no longer clear it.
    func testSameStatusMetadataRefreshPreservesTheEdgeAndOutrunsAnOlderReceipt() {
        var reducer = makeReducer()
        let edgeObservedAt = Date(timeIntervalSince1970: 1000)
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        reducer.reconcile(
            samples: [sample(0, status: .idle)],
            linkSetRevision: 1,
            deliverable: true,
            observedAt: edgeObservedAt
        )
        let claimed = tryUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(claimed.observedAt, edgeObservedAt)
        XCTAssertFalse(claimed.idleForSend)
        let staleReceipt = AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: reducer.snapshot)

        reducer.reconcile(
            samples: [sample(0, status: .idle, idleForSend: true, preview: "Done.")],
            linkSetRevision: 1,
            deliverable: true,
            observedAt: Date(timeIntervalSince1970: 5000)
        )
        let refreshed = tryUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(refreshed.fromStatus, .running)
        XCTAssertEqual(refreshed.toStatus, .idle)
        XCTAssertEqual(
            refreshed.observedAt,
            Date(timeIntervalSince1970: 5000),
            "readiness and observed_at must describe the same sampled instant"
        )
        XCTAssertTrue(refreshed.idleForSend)
        XCTAssertEqual(refreshed.latestVisibleAssistantPreview, "Done.")
        XCTAssertGreaterThan(refreshed.changeSequence, claimed.changeSequence)

        reducer.apply(staleReceipt)
        XCTAssertEqual(
            reducer.snapshot.entries.map(transition),
            ["running->idle"],
            "a receipt rendered before the refresh cannot acknowledge what it never carried"
        )
    }

    /// A sample carries only what the observer is actually shown or gated on.
    ///
    /// Target-side input provenance used to ride along here purely to feed a human-rearm fence, and a
    /// change to it produced an otherwise invisible metadata refresh: a new `changeSequence`, a fresh
    /// `observed_at`, and an acknowledged receipt invalidated, all with identical rendered content.
    /// With that fence gone the sample is rendering/readiness only, so two observations that look the
    /// same to the observer *are* the same and nothing republishes.
    func testSamplesWithIdenticalRenderedContentProduceNoMetadataRefresh() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        reducer.reconcile(
            samples: [sample(0, status: .idle, idleForSend: true, preview: "Done.")],
            linkSetRevision: 1,
            deliverable: true,
            observedAt: Date(timeIntervalSince1970: 1000)
        )
        let first = tryUnwrap(reducer.snapshot.entries.first)

        // Byte-identical rendered content, observed later. Nothing about the target's own input
        // history is representable any more, so there is nothing left to refresh on.
        reducer.reconcile(
            samples: [sample(0, status: .idle, idleForSend: true, preview: "Done.")],
            linkSetRevision: 1,
            deliverable: true,
            observedAt: Date(timeIntervalSince1970: 9000)
        )
        let second = tryUnwrap(reducer.snapshot.entries.first)

        XCTAssertEqual(second.changeSequence, first.changeSequence)
        XCTAssertEqual(second.edgeSequence, first.edgeSequence)
        XCTAssertEqual(second.observedAt, first.observedAt)
    }

    /// Readiness is a point-in-time fact about an idle target, never an upstream assertion.
    func testReadinessIsForcedFalseUnlessTheFinalStatusIsIdle() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle)], linkSetRevision: 1)
        reducer.reconcile(
            samples: [sample(0, status: .waiting, idleForSend: true)],
            linkSetRevision: 1,
            deliverable: true
        )
        XCTAssertFalse(tryUnwrap(reducer.snapshot.entries.first).idleForSend)
    }

    /// Suppression is structural: metadata churn must not re-arm a wake that already failed, but a
    /// genuinely new edge must.
    func testWakeFingerprintIgnoresMetadataAndTracksStructuralChange() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        reducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)
        let original = reducer.snapshot.wakeEligibilityFingerprint

        reducer.reconcile(
            samples: [sample(0, status: .idle, idleForSend: true, preview: "Done.")],
            linkSetRevision: 1,
            deliverable: true
        )
        XCTAssertEqual(reducer.snapshot.wakeEligibilityFingerprint, original)

        reducer.reconcile(samples: [sample(0, status: .waiting)], linkSetRevision: 1, deliverable: true)
        XCTAssertNotEqual(reducer.snapshot.wakeEligibilityFingerprint, original)
    }

    func testAcknowledgedThenRepeatedIdenticalEdgeGetsANewWakeOccurrence() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        reducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)
        let firstSnapshot = reducer.snapshot
        let firstFingerprint = firstSnapshot.wakeEligibilityFingerprint

        reducer.apply(AgentSessionLinkPassiveStatusNotices.Receipt(snapshot: firstSnapshot))
        XCTAssertFalse(reducer.snapshot.hasDeliverableContent)
        reducer.reconcile(samples: [sample(0, status: .running)], linkSetRevision: 1, deliverable: true)
        reducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)

        XCTAssertTrue(reducer.snapshot.hasDeliverableContent)
        XCTAssertNotEqual(
            reducer.snapshot.wakeEligibilityFingerprint,
            firstFingerprint,
            "a later independent edge with the same statuses must recover from old suppression"
        )
    }

    func testEnteringRunningClearsStaleCurrentStateAndLaterCompletionIsFresh() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle)], linkSetRevision: 1)
        reducer.reconcile(samples: [sample(0, status: .waiting)], linkSetRevision: 1, deliverable: true)
        let staleSequence = tryUnwrap(reducer.snapshot.entries.first).changeSequence

        reducer.reconcile(samples: [sample(0, status: .running)], linkSetRevision: 1, deliverable: true)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)

        reducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)
        let completion = tryUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(transition(completion), "running->idle")
        XCTAssertGreaterThan(completion.changeSequence, staleSequence)
    }

    func testUnavailableRevocationAndEndpointReplacementDiscardStateAndRebaseline() {
        var reducer = makeReducer()
        reducer.enable(
            samples: [sample(0, status: .running), sample(1, status: .running)],
            linkSetRevision: 1
        )
        reducer.reconcile(
            samples: [sample(0, status: .idle), sample(1, status: .idle)],
            linkSetRevision: 1,
            deliverable: true
        )
        XCTAssertEqual(reducer.snapshot.entries.count, 2)

        reducer.reconcile(
            samples: [sample(0, status: .unavailable), sample(1, status: .idle)],
            linkSetRevision: 1,
            deliverable: true
        )
        XCTAssertEqual(reducer.snapshot.entries.map(\.targetSessionID), [sessionID(1)])

        reducer.reconcile(
            samples: [sample(0, status: .idle), sample(1, status: .idle)],
            linkSetRevision: 1,
            deliverable: true
        )
        XCTAssertEqual(reducer.snapshot.entries.map(\.targetSessionID), [sessionID(1)])

        reducer.reconcile(
            samples: [sample(0, status: .running, endpointGeneration: 99)],
            linkSetRevision: 2,
            deliverable: true
        )
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        reducer.reconcile(
            samples: [sample(0, status: .idle, endpointGeneration: 99)],
            linkSetRevision: 2,
            deliverable: true
        )
        XCTAssertEqual(reducer.snapshot.entries.map(transition), ["running->idle"])
    }

    func testTemporaryNondeliverabilityContinuouslyRebaselinesAndClearsBacklog() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        reducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)
        XCTAssertFalse(reducer.snapshot.entries.isEmpty)

        reducer.reconcile(samples: [sample(0, status: .waiting)], linkSetRevision: 1, deliverable: false)
        XCTAssertTrue(reducer.snapshot.isEnabled)
        XCTAssertFalse(reducer.snapshot.isDeliverable)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)

        reducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: false)
        reducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)

        reducer.reconcile(samples: [sample(0, status: .waiting)], linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(reducer.snapshot.entries.map(transition), ["idle->waiting"])
    }

    func testPendingDetailsAreBoundedToTheSixteenMostRecentInDeterministicOrder() {
        var reducer = makeReducer()
        let baselines = (0 ..< 18).map { sample($0, status: .running) }
        reducer.enable(samples: baselines.reversed(), linkSetRevision: 1)
        reducer.reconcile(
            samples: (0 ..< 18).reversed().map { sample($0, status: .idle) },
            linkSetRevision: 1,
            deliverable: true
        )

        let snapshot = reducer.snapshot
        XCTAssertEqual(snapshot.entries.count, 16)
        XCTAssertEqual(snapshot.entries.map(\.targetSessionID), (2 ..< 18).map(sessionID))
        XCTAssertEqual(snapshot.entries.map(\.changeSequence), Array(3 ... 18).map(UInt64.init))
        XCTAssertEqual(reducer.overflowProduced, 2)
        XCTAssertEqual(reducer.overflowAcknowledged, 0)
        XCTAssertEqual(snapshot.unacknowledgedOverflowCount, 2)
        XCTAssertEqual(snapshot.overflowProduced, 2)
    }

    /// Overflow acknowledgement is a watermark, and a watermark has to be absolute.
    ///
    /// The displayed omitted count is a remainder: it shrinks as receipts land. A receipt echoing it
    /// would acknowledge only the newest cycle's shortfall, so every further cycle would strand more
    /// overflow and the envelope would keep reporting dropped changes that were already accounted for.
    /// Three cycles, because one is exactly the case a delta and a watermark agree on.
    func testRepeatedOverflowCyclesAreFullyAcknowledgedBySuccessiveReceipts() {
        var reducer = makeReducer()
        reducer.enable(samples: (0 ..< 18).map { sample($0, status: .running) }, linkSetRevision: 1)

        // Each pass moves all 18 targets across an actionable edge, so two of them always overflow
        // the sixteen-entry bound.
        for (cycle, status) in [Status.idle, .waiting, .idle].enumerated() {
            reducer.reconcile(
                samples: (0 ..< 18).map { sample($0, status: status) },
                linkSetRevision: 1,
                deliverable: true
            )
            let expectedProduced = UInt64((cycle + 1) * 2)
            let claimed = reducer.snapshot
            XCTAssertEqual(claimed.entries.count, 16, "cycle \(cycle)")
            XCTAssertEqual(claimed.overflowProduced, expectedProduced, "cycle \(cycle)")
            XCTAssertEqual(claimed.unacknowledgedOverflowCount, 2, "cycle \(cycle)")

            reducer.apply(Reducer.Receipt(snapshot: claimed))

            XCTAssertEqual(reducer.overflowAcknowledged, expectedProduced, "cycle \(cycle)")
            XCTAssertEqual(
                reducer.snapshot.unacknowledgedOverflowCount,
                0,
                "cycle \(cycle) left overflow permanently unacknowledgeable"
            )
            XCTAssertTrue(reducer.snapshot.entries.isEmpty, "cycle \(cycle)")
            XCTAssertFalse(reducer.snapshot.hasDeliverableContent, "cycle \(cycle)")
        }
    }

    /// Overflow with no surviving entry is still worth saying, and still has to be acknowledgeable.
    ///
    /// Reached whenever the queue drops changes and then loses every pending entry — here because all
    /// overseen targets stop being observable at once. Gating delivery on a nonempty entry list would
    /// leave the count owed for as long as the observer happened to see no further change.
    func testOverflowSurvivesLosingEveryEntryAndIsDeliverableOnItsOwn() {
        var reducer = overflowReducer()
        reducer.reconcile(
            samples: (0 ..< 18).map { sample($0, status: .unavailable) },
            linkSetRevision: 1,
            deliverable: true
        )

        let claimed = reducer.snapshot
        XCTAssertTrue(claimed.entries.isEmpty)
        XCTAssertEqual(claimed.unacknowledgedOverflowCount, 2)
        XCTAssertEqual(claimed.overflowProduced, 2)
        XCTAssertTrue(
            claimed.hasDeliverableContent,
            "an overflow-only snapshot is the only account the agent gets of what it missed"
        )

        reducer.apply(Reducer.Receipt(snapshot: claimed))

        XCTAssertEqual(reducer.overflowAcknowledged, 2)
        XCTAssertEqual(reducer.snapshot.unacknowledgedOverflowCount, 0)
        XCTAssertFalse(
            reducer.snapshot.hasDeliverableContent,
            "an acknowledged overflow-only batch must not be owed again"
        )
    }

    /// Auto-wake membership rides the reducer, so the snapshot a receipt produces carries it too.
    ///
    /// Every published snapshot is an input to the Auto-wake acceptance fence. A receipt that
    /// republished a lane-less snapshot would read to the fence as "no lane is selected any more",
    /// retracting a live attempt.
    func testAutoWakeLanesSurviveReceiptRepublicationAndAreReplacedWholesale() {
        var reducer = overflowReducer()
        let lanes = (0 ..< 2).map { index in
            Reducer.AutoWakeLane(
                reference: DomainAgentSessionLinkReference(
                    linkID: UUID(uuidString: String(format: "10000000-0000-0000-0000-%012d", index))!,
                    generation: 1
                ),
                targetEndpoint: endpoint(sessionID: sessionID(index), generation: 1),
                targetSessionID: sessionID(index),
                isEffectivelySelected: index == 0
            )
        }
        reducer.setAutoWakeLanes(lanes)
        let claimed = reducer.snapshot
        XCTAssertEqual(claimed.autoWakeLanes, lanes)
        XCTAssertEqual(
            Set(claimed.effectivelySelectedAutoWakeLanesByReference.keys),
            [lanes[0].reference]
        )

        reducer.apply(Reducer.Receipt(
            snapshot: claimed,
            deliveredEntries: Array(claimed.entries.prefix(2)),
            overflowProducedThrough: 1
        ))
        XCTAssertEqual(reducer.snapshot.autoWakeLanes, lanes)

        reducer.setAutoWakeLanes([])
        XCTAssertTrue(reducer.snapshot.autoWakeLanes.isEmpty)
    }

    func testReceiptAcknowledgesOnlyDeliveredEntriesAndRenderedOverflow() {
        var reducer = overflowReducer()
        let claimed = reducer.snapshot
        let delivered = Array(claimed.entries.prefix(2))
        reducer.apply(Reducer.Receipt(
            snapshot: claimed,
            deliveredEntries: delivered,
            overflowProducedThrough: 1
        ))

        XCTAssertEqual(reducer.snapshot.entries.count, 14)
        XCTAssertEqual(reducer.snapshot.unacknowledgedOverflowCount, 1)
        XCTAssertEqual(reducer.snapshot.overflowProduced, 2)
        XCTAssertEqual(reducer.overflowAcknowledged, 1)
        XCTAssertEqual(reducer.lastAcceptedReceiptRevision, claimed.queueRevision)
        XCTAssertGreaterThan(reducer.snapshot.queueRevision, claimed.queueRevision)
    }

    func testInFlightReceiptPreservesNewerStatusAndOverflowProducedAfterClaim() {
        var reducer = overflowReducer()
        let claimed = reducer.snapshot
        let deliveredEntry = tryUnwrap(claimed.entries.first)

        var current = (0 ..< 18).map { sample($0, status: .idle) }
        current[0] = sample(0, status: .waiting)
        current[2] = sample(2, status: .running)
        reducer.reconcile(samples: current, linkSetRevision: 1, deliverable: true)
        current[2] = sample(2, status: .idle)
        reducer.reconcile(samples: current, linkSetRevision: 1, deliverable: true)
        XCTAssertGreaterThan(reducer.overflowProduced, claimed.unacknowledgedOverflowCount)

        reducer.apply(Reducer.Receipt(
            snapshot: claimed,
            deliveredEntries: [deliveredEntry],
            overflowProducedThrough: claimed.overflowProduced
        ))

        let currentEntry = tryUnwrap(reducer.snapshot.entries.first { $0.reference == deliveredEntry.reference })
        XCTAssertGreaterThan(currentEntry.changeSequence, deliveredEntry.changeSequence)
        XCTAssertEqual(transition(currentEntry), "running->idle")
        XCTAssertGreaterThan(reducer.snapshot.unacknowledgedOverflowCount, 0)
    }

    func testPartialStatusReceiptsSettleAfterEqualOrNewerReceipt() {
        for newer in [false, true] {
            var reducer = overflowReducer()
            let old = reducer.snapshot
            let delivered = Array(old.entries.prefix(2))
            if newer {
                XCTAssertEqual(requestAttention(0, reducer: &reducer), .accepted)
            }
            let later = reducer.snapshot
            reducer.apply(Reducer.Receipt(
                snapshot: later, deliveredEntries: [],
                deliveredAttentionRequests: later.attentionRequests,
                overflowProducedThrough: later.overflowProduced
            ))
            let before = reducer.snapshot.queueRevision
            let receipt = Reducer.Receipt(snapshot: old, deliveredEntries: delivered, overflowProducedThrough: 0)
            reducer.apply(receipt)
            XCTAssertTrue(reducer.snapshot.entries.allSatisfy { entry in
                !delivered.contains { $0.reference == entry.reference }
            })
            XCTAssertGreaterThan(reducer.snapshot.queueRevision, before)
            XCTAssertEqual(reducer.lastAcceptedReceiptRevision, later.queueRevision)
            XCTAssertEqual(reducer.overflowAcknowledged, later.overflowProduced)
            let settled = reducer.snapshot
            reducer.apply(receipt)
            XCTAssertEqual(reducer.snapshot, settled)
        }
    }

    func testDuplicateAndOutOfOrderReceiptsAreMonotonicAndIdempotent() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        reducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)
        let revisionOne = reducer.snapshot

        reducer.reconcile(samples: [sample(0, status: .waiting)], linkSetRevision: 1, deliverable: true)
        let revisionTwo = reducer.snapshot
        let receiptTwo = Reducer.Receipt(snapshot: revisionTwo)
        reducer.apply(receiptTwo)
        let afterNewestReceipt = reducer.snapshot
        XCTAssertTrue(afterNewestReceipt.entries.isEmpty)

        reducer.apply(Reducer.Receipt(snapshot: revisionOne))
        reducer.apply(receiptTwo)
        XCTAssertEqual(reducer.snapshot, afterNewestReceipt)
        XCTAssertEqual(reducer.lastAcceptedReceiptRevision, revisionTwo.queueRevision)
    }

    func testAttentionAtCapacityRefusesAtEnqueueAndNeverEvictsOrOverflows() {
        var reducer = makeReducer()
        reducer.enable(
            samples: (0 ... Reducer.maximumPendingAttentionRequestCount)
                .map { sample($0, status: .idle) },
            linkSetRevision: 1
        )

        for index in 0 ..< Reducer.maximumPendingAttentionRequestCount {
            XCTAssertEqual(
                requestAttention(index, reducer: &reducer, requestedAt: Date(timeIntervalSince1970: Double(index))),
                .accepted
            )
        }
        let fullSnapshot = reducer.snapshot

        XCTAssertEqual(
            requestAttention(0, reducer: &reducer, requestedAt: Date(timeIntervalSince1970: 9000)),
            .accepted,
            "a duplicate must reveal no pending-versus-new state"
        )
        XCTAssertEqual(
            reducer.snapshot,
            fullSnapshot,
            "a duplicate must not change ordering, timestamps, revision, or fingerprint"
        )
        XCTAssertEqual(
            requestAttention(
                Reducer.maximumPendingAttentionRequestCount,
                reducer: &reducer,
                requestedAt: Date(timeIntervalSince1970: 10000)
            ),
            .atCapacity
        )
        XCTAssertEqual(reducer.snapshot.attentionRequests.count, Reducer.maximumPendingAttentionRequestCount)
        XCTAssertEqual(reducer.snapshot.attentionRequests.first?.targetSessionID, sessionID(0))
        XCTAssertEqual(reducer.snapshot.attentionRequests.last?.targetSessionID, sessionID(15))
        XCTAssertEqual(reducer.overflowProduced, 0, "refused attention never enters status overflow")
        XCTAssertEqual(reducer.overflowAcknowledged, 0)
    }

    func testStatusOverflowNeverConsumesOrAttributesAttention() {
        var reducer = makeReducer()
        reducer.enable(
            samples: (0 ..< 18).map { sample($0, status: .running) },
            linkSetRevision: 1
        )
        XCTAssertEqual(requestAttention(0, reducer: &reducer), .accepted)
        let occurrence = tryUnwrap(reducer.snapshot.attentionRequests.first).occurrence

        reducer.reconcile(
            samples: (0 ..< 18).map { sample($0, status: .idle) },
            linkSetRevision: 1,
            deliverable: true
        )

        XCTAssertEqual(reducer.snapshot.entries.count, Reducer.maximumPendingTargetCount)
        XCTAssertEqual(reducer.snapshot.unacknowledgedOverflowCount, 2)
        XCTAssertEqual(reducer.snapshot.attentionRequests.map(\.occurrence), [occurrence])
    }

    func testAttentionSurvivesStatusChurnAndIsClearedByLifecycleInvalidation() {
        var reducer = makeReducer()
        reducer.enable(
            samples: [sample(0, status: .running), sample(1, status: .running)],
            linkSetRevision: 1
        )
        XCTAssertEqual(requestAttention(0, reducer: &reducer), .accepted)
        XCTAssertEqual(requestAttention(1, reducer: &reducer), .accepted)

        reducer.reconcile(
            samples: [sample(0, status: .idle), sample(1, status: .waiting)],
            linkSetRevision: 1,
            deliverable: true
        )
        XCTAssertEqual(
            Set(reducer.snapshot.attentionRequests.map(\.targetSessionID)),
            [sessionID(0), sessionID(1)]
        )

        reducer.reconcile(
            samples: [sample(1, status: .waiting)],
            linkSetRevision: 2,
            deliverable: true
        )
        XCTAssertEqual(reducer.snapshot.attentionRequests.map(\.targetSessionID), [sessionID(1)])

        reducer.reconcile(
            samples: [sample(1, status: .unavailable)],
            linkSetRevision: 2,
            deliverable: true
        )
        XCTAssertTrue(reducer.snapshot.attentionRequests.isEmpty)

        reducer.enable(samples: [sample(0, status: .idle)], linkSetRevision: 3)
        XCTAssertEqual(requestAttention(0, reducer: &reducer, linkSetRevision: 3), .accepted)
        reducer.disable(linkSetRevision: 3)
        XCTAssertTrue(reducer.snapshot.attentionRequests.isEmpty)
    }

    func testStaleReceiptDoesNotClearSuccessorAttentionOccurrence() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle)], linkSetRevision: 1)
        XCTAssertEqual(requestAttention(0, reducer: &reducer), .accepted)
        let firstSnapshot = reducer.snapshot
        let firstOccurrence = tryUnwrap(firstSnapshot.attentionRequests.first).occurrence

        reducer.apply(Reducer.Receipt(snapshot: firstSnapshot))
        XCTAssertTrue(reducer.snapshot.attentionRequests.isEmpty)
        XCTAssertEqual(requestAttention(0, reducer: &reducer), .accepted)
        let successorOccurrence = tryUnwrap(reducer.snapshot.attentionRequests.first).occurrence
        XCTAssertNotEqual(successorOccurrence, firstOccurrence)

        reducer.apply(Reducer.Receipt(snapshot: firstSnapshot))
        XCTAssertEqual(reducer.snapshot.attentionRequests.map(\.occurrence), [successorOccurrence])
    }

    func testAttentionReceiptAppliesIndependentlyOfGlobalQueueRevisionGate() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        XCTAssertEqual(requestAttention(0, reducer: &reducer), .accepted)
        let olderAttentionClaim = reducer.snapshot

        reducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)
        let newerStatusClaim = reducer.snapshot
        reducer.apply(Reducer.Receipt(
            snapshot: newerStatusClaim,
            deliveredAttentionRequests: []
        ))
        XCTAssertEqual(reducer.lastAcceptedReceiptRevision, newerStatusClaim.queueRevision)
        XCTAssertEqual(reducer.snapshot.attentionRequests.count, 1)

        reducer.apply(Reducer.Receipt(snapshot: olderAttentionClaim))
        XCTAssertTrue(
            reducer.snapshot.attentionRequests.isEmpty,
            "an older claim that rendered the exact occurrence must still settle it"
        )
        XCTAssertEqual(reducer.lastAcceptedReceiptRevision, newerStatusClaim.queueRevision)
    }

    func testStandaloneAttentionRefreshesMetadataWithoutNewOccurrenceOrFingerprint() throws {
        var reducer = makeReducer()
        let baselineObservedAt = Date(timeIntervalSince1970: 900)
        let initialWaitingOn = try XCTUnwrap(DomainAgentSessionWaitingOn(
            summary: "Initial dependency",
            declaredAt: Date(timeIntervalSince1970: 800)
        ))
        reducer.enable(
            samples: [sample(
                0,
                name: "Initial target",
                status: .idle,
                waitingOn: initialWaitingOn,
                preview: "Still working."
            )],
            linkSetRevision: 1,
            observedAt: baselineObservedAt
        )
        let requestedAt = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(requestAttention(0, reducer: &reducer, requestedAt: requestedAt), .accepted)
        let originalSnapshot = reducer.snapshot
        let original = try XCTUnwrap(originalSnapshot.attentionRequests.first)
        XCTAssertEqual(original.displayName, "Initial target")
        XCTAssertEqual(original.observedAt, baselineObservedAt)
        XCTAssertEqual(original.waitingOn, initialWaitingOn)
        XCTAssertEqual(original.latestVisibleAssistantPreview, "Still working.")
        XCTAssertNotEqual(
            original.observedAt,
            original.requestedAt,
            "the request timestamp must not be relabeled as the older status observation time"
        )
        let waitingOn = try XCTUnwrap(DomainAgentSessionWaitingOn(
            summary: "Review the final build",
            declaredAt: Date(timeIntervalSince1970: 1500)
        ))

        reducer.reconcile(
            samples: [sample(
                0,
                name: "Current target",
                status: .idle,
                idleForSend: true,
                waitingOn: waitingOn,
                preview: "Build is ready."
            )],
            linkSetRevision: 1,
            deliverable: true,
            observedAt: Date(timeIntervalSince1970: 2000)
        )

        let refreshedSnapshot = reducer.snapshot
        let refreshed = try XCTUnwrap(refreshedSnapshot.attentionRequests.first)
        XCTAssertEqual(refreshed.occurrence, original.occurrence)
        XCTAssertEqual(original.reason, .requestedAttention)
        XCTAssertEqual(refreshed.reason, original.reason)
        XCTAssertEqual(refreshed.requestedAt, requestedAt)
        XCTAssertEqual(refreshed.displayName, "Current target")
        XCTAssertEqual(refreshed.status, .idle)
        XCTAssertTrue(refreshed.idleForSend)
        XCTAssertEqual(refreshed.waitingOn, waitingOn)
        XCTAssertEqual(refreshed.latestVisibleAssistantPreview, "Build is ready.")
        XCTAssertEqual(refreshed.observedAt, Date(timeIntervalSince1970: 2000))
        XCTAssertEqual(
            refreshedSnapshot.wakeEligibilityFingerprint,
            originalSnapshot.wakeEligibilityFingerprint,
            "presentation-only refresh must not create a fresh attention occurrence"
        )
        XCTAssertGreaterThan(refreshedSnapshot.queueRevision, originalSnapshot.queueRevision)
    }

    func testOldEpochReceiptDisableAndLastLinkRemovalCannotResurrectQueueState() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        reducer.reconcile(samples: [sample(0, status: .idle)], linkSetRevision: 1, deliverable: true)
        let claimed = reducer.snapshot

        try reducer.apply(Reducer.Receipt(
            queueEpoch: XCTUnwrap(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")),
            queueRevision: claimed.queueRevision,
            deliveredStatuses: claimed.entries.map(Reducer.DeliveredStatus.init),
            overflowProducedThrough: 0
        ))
        XCTAssertEqual(reducer.snapshot.entries.count, 1)

        reducer.disable(linkSetRevision: 1)
        XCTAssertFalse(reducer.snapshot.isEnabled)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        reducer.apply(Reducer.Receipt(snapshot: claimed))
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)

        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 2)
        reducer.reconcile(samples: [], linkSetRevision: 3, deliverable: true)
        XCTAssertFalse(reducer.snapshot.isEnabled)
        XCTAssertFalse(reducer.snapshot.isDeliverable)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        XCTAssertEqual(reducer.snapshot.linkSetRevision, 3)
    }

    // MARK: - Fixtures

    private func makeReducer() -> Reducer {
        Reducer(
            observerEndpoint: endpoint(sessionID: observerSessionID, generation: 1),
            queueEpoch: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
        )
    }

    private func overflowReducer() -> Reducer {
        var reducer = makeReducer()
        reducer.enable(
            samples: (0 ..< 18).map { sample($0, status: .running) },
            linkSetRevision: 1
        )
        reducer.reconcile(
            samples: (0 ..< 18).map { sample($0, status: .idle) },
            linkSetRevision: 1,
            deliverable: true
        )
        return reducer
    }

    @discardableResult
    private func requestAttention(
        _ index: Int,
        reducer: inout Reducer,
        linkSetRevision: UInt64 = 1,
        requestedAt: Date = Date()
    ) -> Reducer.AttentionRequestResult {
        let target = sample(index, status: .idle)
        return reducer.requestAttention(
            reference: target.reference,
            targetEndpoint: target.targetEndpoint,
            targetSessionID: target.targetSessionID,
            linkSetRevision: linkSetRevision,
            requestedAt: requestedAt
        )
    }

    private func sample(
        _ index: Int,
        name: String? = nil,
        status: Status,
        endpointGeneration: UInt64 = 1,
        idleForSend: Bool = false,
        waitingOn: DomainAgentSessionWaitingOn? = nil,
        preview: String? = nil,
        runFacts: AgentRunQuietFacts? = nil
    ) -> Reducer.Sample {
        let targetSessionID = sessionID(index)
        return Reducer.Sample(
            reference: DomainAgentSessionLinkReference(
                linkID: UUID(uuidString: String(format: "10000000-0000-0000-0000-%012d", index))!,
                generation: 1
            ),
            targetEndpoint: endpoint(sessionID: targetSessionID, generation: endpointGeneration),
            targetSessionID: targetSessionID,
            displayName: name ?? "Target \(index)",
            status: status,
            idleForSend: idleForSend,
            waitingOn: waitingOn,
            latestVisibleAssistantPreview: preview,
            runFacts: runFacts
        )
    }

    private func endpoint(
        sessionID: UUID,
        generation: UInt64
    ) -> DomainAgentSessionLinkEndpointIdentity {
        DomainAgentSessionLinkEndpointIdentity(
            windowID: Int(generation),
            workspaceID: UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!,
            tabID: UUID(uuidString: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC")!,
            sessionID: sessionID,
            persistentBindingGeneration: UUID(uuidString: "DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD"),
            bindingTransitionGeneration: generation
        )
    }

    private var observerSessionID: UUID {
        UUID(uuidString: "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE")!
    }

    private func sessionID(_ index: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index))!
    }

    private func transition(_ entry: Reducer.PendingEntry) -> String {
        "\(entry.fromStatus.rawValue)->\(entry.toStatus.rawValue)"
    }

    private func tryUnwrap<T>(
        _ value: T?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> T {
        guard let value else {
            XCTFail("Expected non-nil value", file: file, line: line)
            fatalError("Expected non-nil value")
        }
        return value
    }
}

extension AgentSessionLinkPassiveStatusNoticeTests {
    private func facts(_ settled: UInt64, _ ordinary: UInt64) -> AgentRunQuietFacts {
        AgentRunQuietFacts(settledThrough: settled, ordinaryThrough: ordinary)!
    }

    private func observe(_ reducer: inout Reducer, _ status: Status, _ proof: AgentRunQuietFacts?, index: Int = 0) {
        reducer.reconcile(samples: [sample(index, status: status, runFacts: proof)], linkSetRevision: 1, deliverable: true)
    }

    func testF7r1DroppedOrdinaryThenQuietSamplesCreateTruthfulIdleCoverageOnce() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
        observe(&reducer, .idle, facts(10, 9))
        let entry = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(transition(entry), "idle->idle")
        XCTAssertTrue(entry.isRoutineWakeEligible)
        XCTAssertEqual(entry.ordinaryThrough, 9)
        XCTAssertEqual(reducer.deliveredRunThrough(for: entry.reference), 8)
        let fingerprint = reducer.snapshot.wakeEligibilityFingerprint
        observe(&reducer, .idle, facts(11, 9))
        XCTAssertEqual(reducer.snapshot.wakeEligibilityFingerprint, fingerprint, "quiet settlement changes cutoff, not failed occurrence")
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
        reducer.apply(receipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: entry.reference), 11)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        observe(&reducer, .idle, facts(12, 9))
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
    }

    func testF5ReceiptNinePaysBeforeRunningCleanupAndCannotPayOrdinaryTen() throws {
        for ordinarySuccessor in [false, true] {
            var reducer = makeReducer()
            reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
            observe(&reducer, .idle, facts(9, 9))
            let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
            let reference = try XCTUnwrap(reducer.snapshot.entries.first?.reference)
            observe(&reducer, .running, facts(9, 9))
            XCTAssertEqual(reducer.snapshot.entries.first?.toStatus, .running)
            reducer.apply(receipt)
            XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 9)
            XCTAssertTrue(reducer.snapshot.entries.isEmpty, "paid coverage-only running row retires independently of status guard")
            observe(&reducer, .idle, facts(10, ordinarySuccessor ? 10 : 9))
            XCTAssertEqual(reducer.snapshot.entries.count, ordinarySuccessor ? 1 : 0)
            if ordinarySuccessor {
                reducer.apply(receipt)
                XCTAssertEqual(reducer.snapshot.entries.first?.ordinaryThrough, 10)
                XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 9)
            }
        }
    }

    func testQuietIntervalPreservesFailedIdentityButUnpairedCloseAdvancesItAcrossBothOrigins() throws {
        for origin in [Status.idle, .running] {
            for paired in [false, true] {
                var reducer = makeReducer()
                reducer.enable(samples: [sample(0, status: origin, runFacts: facts(8, 8))], linkSetRevision: 1)
                observe(&reducer, .idle, facts(9, 9))
                let fingerprint = reducer.snapshot.wakeEligibilityFingerprint
                let oldEdge = try XCTUnwrap(reducer.snapshot.entries.first?.edgeSequence)
                observe(&reducer, .running, facts(9, 9))
                observe(&reducer, .idle, paired ? facts(10, 9) : nil)
                let entry = try XCTUnwrap(reducer.snapshot.entries.first)
                XCTAssertEqual(entry.fromStatus, origin)
                XCTAssertEqual(entry.edgeSequence == oldEdge, paired)
                XCTAssertEqual(reducer.snapshot.wakeEligibilityFingerprint == fingerprint, paired)
                XCTAssertEqual(entry.isRoutineWakeEligible, paired || origin == .running)
                if !paired {
                    let unknownReceipt = Reducer.Receipt(snapshot: reducer.snapshot)
                    reducer.apply(unknownReceipt)
                    XCTAssertEqual(reducer.deliveredRunThrough(for: entry.reference), 8)
                    XCTAssertFalse(try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible)
                    for _ in 0 ..< 5 {
                        observe(&reducer, .idle, nil)
                    }
                    XCTAssertFalse(try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible)
                    observe(&reducer, .idle, facts(10, 9))
                    XCTAssertTrue(try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible)
                    reducer.apply(.init(snapshot: reducer.snapshot))
                    XCTAssertEqual(reducer.deliveredRunThrough(for: entry.reference), 10)
                    XCTAssertTrue(reducer.snapshot.entries.isEmpty)
                }
            }
        }
    }

    func testUnavailableAndUnpairedRunningResumeRecoverFirstFreshIdleWithoutRebaseline() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
        let reference = sample(0, status: .idle).reference
        observe(&reducer, .idle, facts(9, 9))
        observe(&reducer, .unavailable, nil)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 8)
        observe(&reducer, .running, nil)
        observe(&reducer, .idle, nil)
        reducer.apply(.init(snapshot: reducer.snapshot))
        observe(&reducer, .idle, facts(10, 9))
        XCTAssertEqual(reducer.snapshot.entries.first?.ordinaryThrough, 9)
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 8)
        reducer.apply(.init(snapshot: reducer.snapshot))
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 10)
        for _ in 0 ..< 5 {
            observe(&reducer, .idle, facts(10, 9))
        }
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
    }

    func testUnknownOnlyAcceptedStatusClearsWithoutInventingDeliveredPosition() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        observe(&reducer, .idle, nil)
        let reference = try XCTUnwrap(reducer.snapshot.entries.first?.reference)
        reducer.apply(.init(snapshot: reducer.snapshot))
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        XCTAssertNil(reducer.deliveredRunThrough(for: reference))
    }

    func testUnpairedWaitingAcceptanceRetainsInertCoverageAndNextRealWaitingEdge() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
        observe(&reducer, .idle, facts(9, 9))
        observe(&reducer, .waiting, nil)
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
        let reference = try XCTUnwrap(reducer.snapshot.entries.first?.reference)
        reducer.apply(receipt)
        let settled = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(transition(settled), "waiting->waiting")
        XCTAssertFalse(settled.isRoutineWakeEligible)
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 8)
        for _ in 0 ..< 5 {
            observe(&reducer, .waiting, facts(9, 9))
        }
        XCTAssertFalse(try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible)
        let failed = reducer.snapshot.wakeEligibilityFingerprint
        observe(&reducer, .running, facts(9, 9))
        observe(&reducer, .waiting, facts(9, 9))
        let fresh = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(transition(fresh), "running->waiting")
        XCTAssertTrue(fresh.isRoutineWakeEligible)
        XCTAssertNotEqual(reducer.snapshot.wakeEligibilityFingerprint, failed)
        reducer.apply(receipt)
        XCTAssertEqual(reducer.snapshot.entries.first, fresh, "old receipt cannot demote the new actionable edge")
        observe(&reducer, .idle, facts(10, 10))
        reducer.apply(.init(snapshot: reducer.snapshot))
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 10)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
    }

    func testSameStatusUnpairedRefreshPaysOnlyItsFrozenOlderCutoff() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
        observe(&reducer, .idle, facts(9, 9))
        reducer.reconcile(samples: [sample(0, status: .idle, preview: "new metadata")], linkSetRevision: 1, deliverable: true)
        let entry = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertNil(entry.runFacts, "older cutoff is payment, never current fresh admission proof")
        XCTAssertEqual(entry.receiptSettledThrough, 9)
        XCTAssertFalse(entry.isRoutineWakeEligible)
        reducer.apply(.init(snapshot: reducer.snapshot))
        XCTAssertEqual(reducer.deliveredRunThrough(for: entry.reference), 9)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
    }

    func testRegressingPairCannotSupplyFreshProofOrReplaceCachedCoverage() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
        observe(&reducer, .idle, facts(10, 9))
        observe(&reducer, .running, nil)
        observe(&reducer, .idle, facts(9, 8))
        let entry = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertNil(entry.runFacts)
        XCTAssertEqual(entry.ordinaryThrough, 9)
        XCTAssertFalse(entry.isRoutineWakeEligible)
        observe(&reducer, .idle, facts(11, 10))
        XCTAssertEqual(reducer.snapshot.entries.first?.ordinaryThrough, 10)
        XCTAssertTrue(try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible)
    }

    func testFirstPairedFactsAtSettlementBaselineSilentlyWhilePairedRestingBaselineOwesTheRun() throws {
        // Unpaired seed: the first paired facts arrive already settled, so they are the baseline.
        var unpaired = makeReducer()
        unpaired.enable(samples: [sample(0, status: .idle)], linkSetRevision: 1)
        observe(&unpaired, .idle, facts(1, 1))
        XCTAssertTrue(unpaired.snapshot.entries.isEmpty, "unknown is never zero; first paired facts baseline")
        XCTAssertEqual(unpaired.deliveredRunThrough(for: sample(0, status: .idle).reference), 1)

        // A paired resting baseline makes the same settled ordinary run owed and routine-eligible.
        var paired = makeReducer()
        paired.enable(samples: [sample(0, status: .idle, runFacts: facts(0, 0))], linkSetRevision: 1)
        observe(&paired, .idle, facts(1, 1))
        let owed = try XCTUnwrap(paired.snapshot.entries.first)
        XCTAssertEqual(owed.ordinaryThrough, 1)
        XCTAssertTrue(owed.isRoutineWakeEligible)
    }

    func testMissedOrdinaryRunCoalescesALaterRealCompletionFirstToFinal() throws {
        // Missed running frame: the settled ordinary run is idle -> idle coverage, and a later real
        // running -> idle keeps that first-to-final origin while still admitting.
        var missed = makeReducer()
        missed.enable(samples: [sample(0, status: .idle, runFacts: facts(0, 0))], linkSetRevision: 1)
        observe(&missed, .idle, facts(1, 1))
        observe(&missed, .running, facts(1, 1))
        observe(&missed, .idle, facts(1, 1))
        let coalesced = try XCTUnwrap(missed.snapshot.entries.first)
        XCTAssertEqual(transition(coalesced), "idle->idle")
        XCTAssertTrue(coalesced.isRoutineWakeEligible)

        // Observed running frame: the same ordinary run is a running -> idle completion edge.
        var observed = makeReducer()
        observed.enable(samples: [sample(0, status: .idle, runFacts: facts(0, 0))], linkSetRevision: 1)
        observe(&observed, .running, facts(0, 0))
        observe(&observed, .idle, facts(1, 1))
        let edge = try XCTUnwrap(observed.snapshot.entries.first)
        XCTAssertEqual(transition(edge), "running->idle")
        XCTAssertTrue(edge.isRoutineWakeEligible)
    }

    func testQuietCyclesDoNotReRepresentOverflowedOrdinaryCoverageOrRearmFailedWake() throws {
        var reducer = makeReducer()
        let lanes = 0 ..< 18
        func all(_ status: Status, _ proof: AgentRunQuietFacts) -> [Reducer.Sample] {
            lanes.map { sample($0, status: status, runFacts: proof) }
        }
        reducer.enable(samples: all(.idle, facts(8, 8)), linkSetRevision: 1)
        // Lane 0 is rendered first, so its row is the oldest and is evicted below.
        reducer.reconcile(
            samples: [sample(0, status: .idle, runFacts: facts(9, 9))] + Array(all(.idle, facts(8, 8)).dropFirst()),
            linkSetRevision: 1,
            deliverable: true
        )
        let lateReceipt = Reducer.Receipt(snapshot: reducer.snapshot)
        reducer.reconcile(samples: all(.idle, facts(9, 9)), linkSetRevision: 1, deliverable: true)
        let evicted = sample(0, status: .idle).reference
        XCTAssertEqual(reducer.snapshot.entries.count, 16)
        XCTAssertEqual(reducer.snapshot.overflowProduced, 2)
        XCTAssertFalse(reducer.snapshot.entries.contains { $0.reference == evicted })
        let failedSnapshot = reducer.snapshot
        let failedIdentity = failedSnapshot.wakeEligibilityFingerprint
        let retained = try XCTUnwrap(failedSnapshot.entries.last)
        let retainedReceipt = Reducer.Receipt(snapshot: failedSnapshot, deliveredEntries: [retained], overflowProducedThrough: 0)

        // Receipts withheld; every cycle is a quiet running -> idle settlement with no new ordinary
        // watermark. Debt already disclosed as anonymous overflow is not a fresh occurrence.
        var settled: UInt64 = 9
        for cycle in 1 ... 4 {
            reducer.reconcile(samples: all(.running, facts(settled, 9)), linkSetRevision: 1, deliverable: true)
            XCTAssertEqual(reducer.snapshot.wakeEligibilityFingerprint, failedIdentity, "running cycle \(cycle)")
            settled += 1
            reducer.reconcile(samples: all(.idle, facts(settled, 9)), linkSetRevision: 1, deliverable: true)
            XCTAssertEqual(reducer.snapshot.overflowProduced, 2, "quiet cycle \(cycle) must not manufacture overflow")
            XCTAssertEqual(reducer.snapshot.entries.count, 16)
            XCTAssertFalse(reducer.snapshot.entries.contains { $0.reference == evicted })
            XCTAssertEqual(
                reducer.snapshot.wakeEligibilityFingerprint,
                failedIdentity,
                "quiet cycle \(cycle) must not re-arm the failed wake identity"
            )
        }
        for lane in lanes {
            XCTAssertEqual(reducer.deliveredRunThrough(for: sample(lane, status: .idle).reference), 8, "eviction and quiet churn never pay")
        }
        XCTAssertEqual(reducer.snapshot.unacknowledgedOverflowCount, 2)

        reducer.reconcile(samples: [sample(0, status: .unavailable)] + Array(all(.idle, facts(settled, 9)).dropFirst()), linkSetRevision: 1, deliverable: true)
        reducer.reconcile(samples: all(.idle, facts(settled, 9)), linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(reducer.snapshot.overflowProduced, 2, "A proof-gap return is not new ordinary coverage")
        XCTAssertFalse(reducer.snapshot.entries.contains { $0.reference == evicted })
        XCTAssertEqual(reducer.snapshot.wakeEligibilityFingerprint, failedIdentity)

        // The late exact receipt still pays its frozen cutoff for the evicted lane.
        reducer.apply(lateReceipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: evicted), 9)

        // A genuinely new ordinary watermark is a new occurrence and may overflow again.
        let newer = [sample(0, status: .idle, runFacts: facts(settled + 1, 10))] + Array(all(.idle, facts(settled, 9)).dropFirst())
        reducer.reconcile(samples: newer, linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(reducer.snapshot.overflowProduced, 3)
        XCTAssertTrue(reducer.snapshot.entries.contains { $0.reference == evicted })
        XCTAssertNotEqual(reducer.snapshot.wakeEligibilityFingerprint, failedIdentity)

        // A partial receipt for a retained row pays only its frozen cutoff, not the quiet closes.
        reducer.apply(retainedReceipt)
        XCTAssertFalse(reducer.snapshot.entries.contains { $0.reference == retained.reference })
        XCTAssertEqual(reducer.deliveredRunThrough(for: retained.reference), 9)
        XCTAssertEqual(reducer.snapshot.unacknowledgedOverflowCount, 3, "the partial receipt did not render overflow")
    }

    func testEvictionDoesNotPayAndAnonymousOverflowCannotPayTargets() {
        var reducer = makeReducer()
        let baseline = (0 ..< 18).map { sample($0, status: .idle, runFacts: facts(8, 8)) }
        reducer.enable(samples: baseline, linkSetRevision: 1)
        reducer.reconcile(samples: [sample(0, status: .idle, runFacts: facts(9, 9))] + Array(baseline.dropFirst()), linkSetRevision: 1, deliverable: true)
        let oldReceipt = Reducer.Receipt(snapshot: reducer.snapshot)
        let newSamples = (0 ..< 18).map { sample($0, status: .idle, runFacts: facts(9, 9)) }
        reducer.reconcile(samples: newSamples, linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(reducer.snapshot.entries.count, 16)
        XCTAssertEqual(reducer.snapshot.overflowProduced, 2)
        let reference = sample(0, status: .idle).reference
        XCTAssertFalse(reducer.snapshot.entries.contains { $0.reference == reference })
        let overflowReceipt = Reducer.Receipt(snapshot: reducer.snapshot, deliveredEntries: [])
        reducer.apply(overflowReceipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 8)
        reducer.apply(oldReceipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 9, "rendered payment precedes missing-row guard")
        let produced = reducer.snapshot.overflowProduced
        for _ in 0 ..< 5 {
            reducer.reconcile(samples: newSamples, linkSetRevision: 1, deliverable: true)
        }
        XCTAssertEqual(reducer.snapshot.overflowProduced, produced)
        var newer = newSamples
        newer[0] = sample(0, status: .idle, runFacts: facts(10, 10))
        reducer.reconcile(samples: newer, linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(reducer.snapshot.overflowProduced, produced + 1)
        XCTAssertEqual(reducer.snapshot.entries.count, 16)
    }

    func testQuietSuccessorCloseRepresentsOrdinaryFirstSampledWhileRunningAndPaysFrozenReceipt() throws {
        var reducer = makeReducer()
        let reference = sample(0, status: .idle).reference
        reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
        // The ordinary close at 9 was missed; its first sample is the successor's running frame.
        observe(&reducer, .running, facts(9, 9))
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 8)

        // Quiet successor 10 cannot suppress the still-unrepresented ordinary settlement 9.
        observe(&reducer, .idle, facts(10, 9))
        XCTAssertEqual(reducer.snapshot.entries.count, 1, "unpaid ordinary 9 must be represented at the quiet close")
        XCTAssertEqual(reducer.snapshot.entries.first?.toStatus, .idle)
        XCTAssertEqual(reducer.snapshot.entries.first?.ordinaryThrough, 9)
        XCTAssertEqual(reducer.snapshot.entries.first?.receiptSettledThrough, 10)
        XCTAssertEqual(reducer.snapshot.entries.first?.isRoutineWakeEligible, true, "ordinary 9 must independently admit")
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 8, "representation is not payment")
        let entry = try XCTUnwrap(reducer.snapshot.entries.first)
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)

        // Unchanged idle cannot churn the row; later quiet facts cannot enlarge this receipt.
        observe(&reducer, .idle, facts(10, 9))
        XCTAssertEqual(reducer.snapshot.entries.first, entry)
        observe(&reducer, .idle, facts(11, 9))
        reducer.apply(receipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 10, "acceptance pays only frozen settled cutoff 10")
        XCTAssertFalse(reducer.snapshot.entries.contains(where: \.isRoutineWakeEligible))
        reducer.apply(.init(snapshot: reducer.snapshot))
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 11)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        observe(&reducer, .idle, facts(12, 9))
        XCTAssertTrue(reducer.snapshot.entries.isEmpty, "paid ordinary coverage cannot echo on quiet settlement")
    }

    func testOrdinaryFirstSampledWhileRunningStillRepresentsAtIdle() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
        observe(&reducer, .running, facts(9, 9))
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        observe(&reducer, .idle, facts(9, 9))
        XCTAssertEqual(reducer.snapshot.entries.first?.ordinaryThrough, 9)
        XCTAssertTrue(try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible)
    }
}

extension AgentSessionLinkPassiveStatusNoticeTests {
    func testBothPristineWaitingCyclesStayDistinctWithAndWithoutRetainedCoverage() throws {
        for coverage in [false, true] {
            for intermediate in [Status.running, .idle] {
                var reducer = makeReducer()
                reducer.enable(samples: [sample(0, status: .waiting, runFacts: coverage ? facts(8, 8) : nil)], linkSetRevision: 1)
                if coverage {
                    observe(&reducer, .idle, facts(9, 9))
                    observe(&reducer, .waiting, facts(9, 9))
                    // This is pristine actionable waiting→idle→waiting net reversion, retaining
                    // only unpaid coverage, not inventing a waiting edge.
                    XCTAssertFalse(try XCTUnwrap(reducer.snapshot.entries.first).isStatusEdge)
                }
                observe(&reducer, intermediate, coverage ? facts(9, 9) : nil)
                observe(&reducer, .waiting, coverage ? facts(9, 9) : nil)
                if intermediate == .running {
                    XCTAssertEqual(reducer.snapshot.entries.first.map(transition), "running->waiting")
                    XCTAssertTrue(try XCTUnwrap(reducer.snapshot.entries.first).isStatusEdge)
                } else if !coverage {
                    XCTAssertTrue(reducer.snapshot.entries.isEmpty)
                }
            }
        }
    }

    func testOlderPaymentPreservesNewerWaitingEdgeAndIndependentAttention() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
        observe(&reducer, .idle, facts(9, 9))
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
        observe(&reducer, .waiting, facts(9, 9))
        XCTAssertEqual(requestAttention(0, reducer: &reducer), .accepted)
        let waiting = try XCTUnwrap(reducer.snapshot.entries.first)
        reducer.apply(receipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: waiting.reference), 9)
        let stillWaiting = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(stillWaiting.fromStatus, waiting.fromStatus)
        XCTAssertEqual(stillWaiting.toStatus, waiting.toStatus)
        XCTAssertEqual(stillWaiting.edgeSequence, waiting.edgeSequence)
        XCTAssertEqual(stillWaiting.changeSequence, waiting.changeSequence)
        XCTAssertEqual(reducer.snapshot.attentionRequests.count, 1)
    }
}

extension AgentSessionLinkPassiveStatusNoticeTests {
    func testF5ReceiptArrivingAfterQuietClosePaysOldDebtWithoutReawakeningRetainedActionableShape() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running, runFacts: facts(8, 8))], linkSetRevision: 1)
        observe(&reducer, .idle, facts(9, 9))
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
        let opening = reducer.snapshot.entries.first?.openingSettledThrough
        observe(&reducer, .running, facts(9, 9))
        observe(&reducer, .idle, facts(10, 9))
        XCTAssertEqual(
            reducer.snapshot.entries.first?.openingSettledThrough,
            opening,
            "proven quiet refresh preserves the pending occurrence boundary"
        )
        XCTAssertTrue(try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible)
        reducer.apply(receipt)
        let retained = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(reducer.deliveredRunThrough(for: retained.reference), 9)
        XCTAssertTrue(retained.isStatusEdge, "newer status metadata was not acknowledged by the older receipt")
        XCTAssertFalse(retained.isRoutineWakeEligible, "the live paid position must reach admission without inventing payment for cutoff 10")
        observe(&reducer, .running, facts(10, 9))
        observe(&reducer, .idle, facts(10, 9))
        XCTAssertTrue(
            try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible,
            "unexplained close cannot inherit the previous quiet interval"
        )
    }
}

extension AgentSessionLinkPassiveStatusNoticeTests {
    func testPacketFivePaidQuietSuccessorUnknownRefreshDoesNotReadmitWithoutNewStatus() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
        observe(&reducer, .running, facts(8, 8))
        observe(&reducer, .idle, facts(9, 9))
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
        let occurrence = try XCTUnwrap(reducer.snapshot.entries.first).edgeSequence
        observe(&reducer, .running, facts(9, 9))
        observe(&reducer, .idle, facts(10, 9))
        reducer.apply(receipt)
        let retained = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(reducer.deliveredRunThrough(for: retained.reference), 9)
        XCTAssertEqual(retained.edgeSequence, occurrence)
        XCTAssertFalse(retained.isRoutineWakeEligible)
        observe(&reducer, .idle, nil)
        let unknown = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(unknown.edgeSequence, occurrence)
        XCTAssertEqual(unknown.ordinaryThrough, 9)
        XCTAssertEqual(reducer.deliveredRunThrough(for: unknown.reference), 9)
        XCTAssertFalse(unknown.isRoutineWakeEligible, "A facts-only refresh cannot re-admit the same paid idle occurrence")
    }

    func testPacketFiveFirstProofDoesNotPayPendingUnknownStatusEdgeWithoutReceipt() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        observe(&reducer, .idle, nil)
        let pending = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertTrue(pending.isRoutineWakeEligible)
        XCTAssertNil(reducer.deliveredRunThrough(for: pending.reference))
        observe(&reducer, .idle, facts(9, 9))
        XCTAssertNil(reducer.deliveredRunThrough(for: pending.reference), "First proof is not acceptance of the already-pending status")
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
        observe(&reducer, .running, facts(9, 9))
        XCTAssertFalse(reducer.snapshot.entries.isEmpty, "The pending ordinary notice remains owed until a receipt names it")
        observe(&reducer, .idle, facts(10, 10))
        reducer.apply(receipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: pending.reference), 9, "The receipt establishes only its rendered cutoff, never a synthetic zero or unseen successor 10")
        XCTAssertEqual(reducer.snapshot.entries.first?.ordinaryThrough, 10)
        XCTAssertTrue(try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible)
        reducer.apply(receipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: pending.reference), 9)
        reducer.apply(.init(snapshot: reducer.snapshot))
        XCTAssertEqual(reducer.deliveredRunThrough(for: pending.reference), 10)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
    }

    func testPacketFiveUnknownOpeningQuietSuccessorDoesNotReadmitPaidOccurrence() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        observe(&reducer, .idle, nil)
        observe(&reducer, .idle, facts(9, 9))
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
        observe(&reducer, .running, facts(9, 9))
        observe(&reducer, .idle, facts(10, 9))
        reducer.apply(receipt)
        let retained = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(reducer.deliveredRunThrough(for: retained.reference), 9)
        XCTAssertFalse(retained.isRoutineWakeEligible, "A positively quiet successor cannot re-admit the paid pending occurrence even when its original opening was unknown")
        observe(&reducer, .running, facts(10, 9))
        observe(&reducer, .idle, facts(10, 9))
        XCTAssertTrue(try XCTUnwrap(reducer.snapshot.entries.first).isRoutineWakeEligible, "A later unexplained close is still ordinary")
    }

    func testPacketFiveUnknownRefreshBeforeReceiptDoesNotDuplicateSameStatusDebt() {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running, runFacts: facts(8, 8))], linkSetRevision: 1)
        observe(&reducer, .idle, facts(9, 9))
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
        observe(&reducer, .idle, nil)
        reducer.apply(receipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: sample(0, status: .idle).reference), 9)
        XCTAssertFalse(reducer.snapshot.entries.contains(where: \.isRoutineWakeEligible), "A metadata-identical facts refresh before acceptance does not create another status occurrence")
    }

    func testPacketFiveNewOrdinaryCloseAfterNilCutoffReceiptRemainsWakeEligible() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        observe(&reducer, .idle, nil)
        observe(&reducer, .idle, facts(9, 9))
        observe(&reducer, .running, facts(9, 9))
        observe(&reducer, .idle, nil)
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
        XCTAssertNil(receipt.deliveredStatuses.first?.settledThrough)
        reducer.apply(receipt)
        let parked = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(parked.fromStatus, .idle)
        XCTAssertEqual(parked.toStatus, .idle)
        XCTAssertNil(reducer.deliveredRunThrough(for: parked.reference), "A nil-cutoff receipt cannot invent payment")
        observe(&reducer, .idle, facts(9, 9))
        observe(&reducer, .running, facts(9, 9))
        observe(&reducer, .idle, facts(10, 10))
        let successor = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(successor.ordinaryThrough, 10)
        XCTAssertNil(reducer.deliveredRunThrough(for: successor.reference))
        XCTAssertTrue(successor.isRoutineWakeEligible, "An entirely new ordinary completion remains wake-eligible after the prior status was rendered without a cutoff")
    }

    func testPacketFiveParkedUnknownCoverageNeedsFreshProofAndKnownCutoffPayment() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .running)], linkSetRevision: 1)
        observe(&reducer, .idle, nil)
        observe(&reducer, .idle, facts(9, 9))
        observe(&reducer, .running, facts(9, 9))
        observe(&reducer, .idle, nil)
        reducer.apply(.init(snapshot: reducer.snapshot))
        let parked = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertFalse(parked.isRoutineWakeEligible, "Unknown facts alone cannot independently re-admit parked coverage")
        XCTAssertNil(reducer.deliveredRunThrough(for: parked.reference))
        observe(&reducer, .idle, facts(9, 9))
        let owed = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertTrue(owed.isRoutineWakeEligible, "Fresh idle proof admits coverage whose payment remains unknown")
        XCTAssertEqual(owed.receiptSettledThrough, 9)
        XCTAssertNil(reducer.deliveredRunThrough(for: owed.reference), "Fresh proof is not a receipt")
        let receipt = Reducer.Receipt(snapshot: reducer.snapshot)
        reducer.apply(receipt)
        XCTAssertEqual(reducer.deliveredRunThrough(for: owed.reference), 9)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
        reducer.apply(receipt)
        observe(&reducer, .idle, facts(10, 9))
        XCTAssertTrue(reducer.snapshot.entries.isEmpty, "A later certified quiet close cannot create new ordinary debt after actual payment")
    }

    func testPacketFiveFreshLaneFirstProofStillBaselinesSilentlyWithoutPendingEdge() {
        var reducer = makeReducer()
        let reference = sample(0, status: .idle).reference
        reducer.enable(samples: [sample(0, status: .idle)], linkSetRevision: 1)
        XCTAssertNil(reducer.deliveredRunThrough(for: reference))
        observe(&reducer, .idle, facts(9, 9))
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 9)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty, "First proof on a fresh lane does not wake for history")
        observe(&reducer, .running, facts(9, 9))
        observe(&reducer, .idle, facts(10, 10))
        XCTAssertEqual(reducer.snapshot.entries.first?.ordinaryThrough, 10)
        XCTAssertEqual(reducer.snapshot.entries.first?.isRoutineWakeEligible, true)
    }

    func testUnavailableCacheRejectsRegressingFirstReturnBeforeFreshIdleRecovery() throws {
        var reducer = makeReducer()
        reducer.enable(samples: [sample(0, status: .idle, runFacts: facts(8, 8))], linkSetRevision: 1)
        observe(&reducer, .idle, facts(9, 9))
        let reference = try XCTUnwrap(reducer.snapshot.entries.first?.reference)
        observe(&reducer, .unavailable, nil)
        observe(&reducer, .idle, facts(10, 8))
        XCTAssertTrue(reducer.snapshot.entries.isEmpty, "a regressing return is not fresh proof")
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 8)
        observe(&reducer, .idle, facts(10, 9))
        let restored = try XCTUnwrap(reducer.snapshot.entries.first)
        XCTAssertEqual(transition(restored), "idle->idle")
        XCTAssertEqual(restored.ordinaryThrough, 9)
        XCTAssertTrue(restored.isRoutineWakeEligible)
        reducer.apply(.init(snapshot: reducer.snapshot))
        XCTAssertEqual(reducer.deliveredRunThrough(for: reference), 10)
        XCTAssertTrue(reducer.snapshot.entries.isEmpty)
    }

    func testOverseerMessageQueueBoundsSpacingNonCoalescingAndReceipting() throws {
        var reducer = makeReducer()
        let s1 = sample(0, status: .running)
        let s2 = sample(1, status: .idle)
        reducer.enable(samples: [s1, s2], linkSetRevision: 1)

        reducer.reconcile(samples: [sample(0, status: .idle), s2], linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(
            reducer.requestAttention(
                reference: s1.reference, targetEndpoint: s1.targetEndpoint,
                targetSessionID: s1.targetSessionID, linkSetRevision: 1
            ),
            .accepted
        )

        let t0 = ContinuousClock.now
        let queuedAt = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(
            reducer.enqueueOverseerMessage(
                reference: s1.reference, sourceEndpoint: s1.targetEndpoint, linkSetRevision: 1,
                body: "First update", queuedAt: queuedAt, nowMonotonic: t0
            ),
            .accepted
        )
        // 2nd message while occupied -> messagePending (never overwrites or coalesces)
        XCTAssertEqual(
            reducer.enqueueOverseerMessage(
                reference: s1.reference, sourceEndpoint: s1.targetEndpoint, linkSetRevision: 1,
                body: "Second update", queuedAt: queuedAt.addingTimeInterval(1),
                nowMonotonic: t0.advanced(by: .seconds(1))
            ),
            .messagePending
        )
        let snap1 = reducer.snapshot
        XCTAssertEqual(snap1.overseerMessages.count, 1)
        XCTAssertEqual(snap1.overseerMessages[0].body, "First update")
        XCTAssertEqual(snap1.entries.count, 1, "message must not evict status rows")
        XCTAssertEqual(snap1.attentionRequests.count, 1, "message must not consume attention slot")
        XCTAssertFalse(
            String(describing: snap1.wakeEligibilityFingerprint).contains("First update"),
            "zero payload text in failure fingerprint"
        )

        // Exact-occurrence receipt clears only that message
        let receipt1 = Reducer.Receipt(
            queueEpoch: snap1.queueEpoch,
            queueRevision: snap1.queueRevision,
            deliveredStatuses: [],
            deliveredAttentionOccurrences: [],
            deliveredOverseerMessageOccurrences: [snap1.overseerMessages[0].occurrence],
            overflowProducedThrough: snap1.overflowProduced
        )
        reducer.apply(receipt1)
        XCTAssertTrue(reducer.snapshot.overseerMessages.isEmpty)
        XCTAssertEqual(reducer.snapshot.entries.count, 1)
        XCTAssertEqual(reducer.snapshot.attentionRequests.count, 1)

        // Within 10s monotonic spacing -> rateLimited; refusal does NOT extend spacing
        XCTAssertEqual(
            reducer.enqueueOverseerMessage(
                reference: s1.reference, sourceEndpoint: s1.targetEndpoint, linkSetRevision: 1,
                body: "Too soon", queuedAt: queuedAt.addingTimeInterval(9),
                nowMonotonic: t0.advanced(by: .seconds(9))
            ),
            .rateLimited
        )
        XCTAssertEqual(
            reducer.enqueueOverseerMessage(
                reference: s1.reference, sourceEndpoint: s1.targetEndpoint, linkSetRevision: 1,
                body: "After 10s", queuedAt: queuedAt.addingTimeInterval(10),
                nowMonotonic: t0.advanced(by: .seconds(10))
            ),
            .accepted
        )
        let successor = try XCTUnwrap(reducer.snapshot.overseerMessages.first)
        XCTAssertNotEqual(successor.occurrence, snap1.overseerMessages[0].occurrence)

        // Stale receipt cannot clear successor
        reducer.apply(receipt1)
        XCTAssertEqual(reducer.snapshot.overseerMessages.map(\.occurrence), [successor.occurrence])

        // Unlink / removal clears pending message and resets raw bytes
        reducer.reconcile(samples: [s2], linkSetRevision: 2, deliverable: true)
        XCTAssertTrue(reducer.snapshot.overseerMessages.isEmpty)
        XCTAssertEqual(reducer.pendingOverseerMessageRawBytes, 0)
    }

    func testOverseerMessageSurvivesSameEndpointStatusGapWithoutResettingSpacing() throws {
        for hasRunFacts in [false, true] {
            var reducer = makeReducer()
            let source = sample(0, status: .idle, runFacts: hasRunFacts ? .init(settledThrough: 1, ordinaryThrough: 1) : nil)
            let gap = sample(0, status: .unavailable)
            let start = ContinuousClock.now
            reducer.enable(samples: [source], linkSetRevision: 1)
            func enqueue(after seconds: Int) -> Reducer.OverseerMessageEnqueueResult {
                reducer.enqueueOverseerMessage(
                    reference: source.reference, sourceEndpoint: source.targetEndpoint, linkSetRevision: 1,
                    body: "Update", nowMonotonic: start.advanced(by: .seconds(seconds))
                )
            }
            XCTAssertEqual(enqueue(after: 0), .accepted)
            let original = try XCTUnwrap(reducer.snapshot.overseerMessages.first)
            reducer.reconcile(samples: [gap], linkSetRevision: 1, deliverable: true)
            XCTAssertEqual(enqueue(after: 1), .unavailable)
            XCTAssertEqual(reducer.pendingOverseerMessageCount, 1)
            XCTAssertEqual(reducer.pendingOverseerMessageRawBytes, original.rawByteCount)

            reducer.reconcile(samples: [source], linkSetRevision: 1, deliverable: true)
            XCTAssertEqual(reducer.snapshot.overseerMessages, [original])
            XCTAssertEqual(enqueue(after: 2), .messagePending)
            reducer.apply(.init(snapshot: reducer.snapshot))
            XCTAssertEqual(enqueue(after: 3), .rateLimited)
            // A gap after payment must not reset the clock either.
            reducer.reconcile(samples: [gap], linkSetRevision: 1, deliverable: true)
            reducer.reconcile(samples: [source], linkSetRevision: 1, deliverable: true)
            XCTAssertEqual(enqueue(after: 9), .rateLimited)
            XCTAssertEqual(enqueue(after: 10), .accepted)
            XCTAssertNotEqual(reducer.snapshot.overseerMessages.first?.occurrence, original.occurrence)
        }
    }

    func testOverseerMessageCannotCrossRevocationEndpointReplacementOrObserverIneligibility() {
        let source = sample(0, status: .idle)
        let sibling = sample(1, status: .idle)
        let replacement = sample(0, status: .idle, endpointGeneration: 2)
        var queued = makeReducer()
        queued.enable(samples: [source, sibling], linkSetRevision: 1)
        XCTAssertEqual(queued.enqueueOverseerMessage(
            reference: source.reference, sourceEndpoint: source.targetEndpoint, linkSetRevision: 1, body: "Private"
        ), .accepted)
        queued.reconcile(samples: [sample(0, status: .unavailable), sibling], linkSetRevision: 1, deliverable: true)
        XCTAssertEqual(queued.pendingOverseerMessageCount, 1)

        for (samples, deliverable) in [([sibling], true), ([replacement, sibling], true), ([source, sibling], false)] {
            var reducer = queued
            reducer.reconcile(samples: samples, linkSetRevision: 2, deliverable: deliverable)
            XCTAssertTrue(reducer.snapshot.overseerMessages.isEmpty)
            XCTAssertEqual(reducer.pendingOverseerMessageRawBytes, 0)
            XCTAssertEqual(reducer.enqueueOverseerMessage(
                reference: source.reference, sourceEndpoint: source.targetEndpoint, linkSetRevision: 2, body: "Stale"
            ), .unavailable)
            reducer.reconcile(samples: [source, sibling], linkSetRevision: 3, deliverable: true)
            XCTAssertTrue(reducer.snapshot.overseerMessages.isEmpty)
        }
    }

    @MainActor
    func testRetainedMessageRequiresTheExactEligibleObserverAtClaim() {
        var reducer = makeReducer()
        let source = sample(0, status: .idle)
        reducer.enable(samples: [source], linkSetRevision: 1)
        XCTAssertEqual(reducer.enqueueOverseerMessage(
            reference: source.reference, sourceEndpoint: source.targetEndpoint, linkSetRevision: 1, body: "Private update"
        ), .accepted)
        reducer.reconcile(samples: [sample(0, status: .unavailable)], linkSetRevision: 1, deliverable: true)
        let snapshot = reducer.snapshot
        let inventory = AgentSessionLinkPromptInventory(
            observerSessionID: observerSessionID, linkSetRevision: 1,
            items: [.init(targetSessionID: source.targetSessionID, displayName: nil, capabilityNames: ["read"], reference: source.reference)]
        )
        func claim(_ observer: DomainAgentSessionLinkEndpointIdentity, eligible: Bool) -> AgentSessionLinkOutboundPromptClaim? {
            let input = AgentSessionLinkPromptEligibility.Input(
                isChildSession: false, isMCPControlled: false, isMCPOriginated: false, roleAllowsOutboundMonitoring: eligible
            )
            return AgentSessionLinkOutboundPromptClaimStore().claim(
                dispatchID: .codexNativeSend(UUID()),
                epoch: .init(endpoint: observer, allowsSupplement: AgentSessionLinkPromptEligibility.allowsSupplement(input)),
                inventory: AgentSessionLinkPromptEligibility.effectiveInventory(inventory, input: input),
                passiveNotices: snapshot, render: AgentSessionLinkPrompts.rendered
            )
        }
        let rebound = endpoint(sessionID: observerSessionID, generation: 2)
        XCTAssertNil(claim(snapshot.observerEndpoint, eligible: false))
        let wrong = claim(rebound, eligible: true)
        XCTAssertNil(wrong?.overseerMessage)
        XCTAssertFalse(wrong?.fragment.contains("Private update") == true)
        XCTAssertTrue(claim(snapshot.observerEndpoint, eligible: true)?.fragment.contains("Private update") == true)
    }

    func testOverseerMessageObserverWideEightMessageAnd128KBQueueCaps() {
        var reducer = makeReducer()
        let samples = (0 ..< 9).map { sample($0, status: .idle) }
        reducer.enable(samples: samples, linkSetRevision: 1)

        let now = ContinuousClock.now
        let maxBody = String(repeating: "a", count: DomainAgentSessionLinkTextBudget.messageMaxBytes)
        for i in 0 ..< 8 {
            XCTAssertEqual(
                reducer.enqueueOverseerMessage(
                    reference: samples[i].reference, sourceEndpoint: samples[i].targetEndpoint,
                    linkSetRevision: 1, body: maxBody, nowMonotonic: now
                ),
                .accepted
            )
        }
        XCTAssertEqual(reducer.pendingOverseerMessageCount, 8)
        XCTAssertEqual(reducer.pendingOverseerMessageRawBytes, 128_000)

        XCTAssertEqual(
            reducer.enqueueOverseerMessage(
                reference: samples[8].reference, sourceEndpoint: samples[8].targetEndpoint,
                linkSetRevision: 1, body: "x", nowMonotonic: now
            ),
            .queueFull
        )
    }

    func testOverseerMessageScale300ObserversBoundedMemory() {
        let now = ContinuousClock.now
        let payload = String(repeating: "x", count: DomainAgentSessionLinkTextBudget.messageMaxBytes)
        var reducers: [Reducer] = []
        reducers.reserveCapacity(300)
        for observerIndex in 0 ..< 300 {
            let observer = DomainAgentSessionLinkEndpointIdentity(
                windowID: observerIndex + 1, workspaceID: UUID(), tabID: UUID(),
                sessionID: UUID(), persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
            )
            let samples = (0 ..< 8).map { sample(observerIndex * 10 + $0, status: .idle) }
            var reducer = Reducer(observerEndpoint: observer)
            reducer.enable(samples: samples, linkSetRevision: 1)
            for i in 0 ..< 8 {
                XCTAssertEqual(
                    reducer.enqueueOverseerMessage(
                        reference: samples[i].reference, sourceEndpoint: samples[i].targetEndpoint,
                        linkSetRevision: 1, body: payload, nowMonotonic: now
                    ),
                    .accepted
                )
            }
            XCTAssertEqual(reducer.pendingOverseerMessageCount, 8)
            XCTAssertEqual(reducer.pendingOverseerMessageRawBytes, 128_000)
            reducers.append(reducer)
        }
        XCTAssertEqual(reducers.count, 300)
    }
}
