import AppKit
import CoreGraphics
import Foundation
import Observation
import os
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDesignSystem
import SwiftUI
import XCTest

final class AgentTranscriptActivationRepaintRemountPolicyTests: XCTestCase {
    func testFinishingSameMeasuredReplyDoesNotDiscardItsScrollView() {
        let tabID = UUID()
        let replyID = UUID()
        let old = AgentTranscriptRestoreSignal(tabID: tabID, bindingsHydrated: true, presentationRevision: 4, largeReplyID: replyID)
        let measured = AgentTranscriptScrollMetrics(contentHeight: 72000, viewportHeight: 712)
        func remount(_ id: UUID?, metrics: AgentTranscriptScrollMetrics) -> AgentTranscriptRehydrateRetryKey? {
            AgentTranscriptActivationRepaintRemountPolicy.remountKey(
                oldSignal: old,
                newSignal: .init(tabID: tabID, bindingsHydrated: true, presentationRevision: 5, largeReplyID: id),
                currentTabID: tabID,
                rehydratePhase: .awaitingLayout(tabID: tabID, presentationRevision: 5, target: .liveBottom),
                lastRemountKey: nil, remountCount: 1, layoutPassToken: 7, metrics: metrics
            )
        }

        XCTAssertNil(remount(replyID, metrics: measured))
        XCTAssertNotNil(remount(UUID(), metrics: measured))
        XCTAssertNotNil(remount(nil, metrics: measured))
        XCTAssertNotNil(remount(replyID, metrics: .init()))
    }

    func testEnteredHydratedLiveBottomActivationProducesRemountKey() {
        let tabID = UUID()
        let key = AgentTranscriptActivationRepaintRemountPolicy.remountKey(
            oldSignal: AgentTranscriptRestoreSignal(tabID: UUID(), bindingsHydrated: true, presentationRevision: 1),
            newSignal: AgentTranscriptRestoreSignal(tabID: tabID, bindingsHydrated: true, presentationRevision: 7),
            currentTabID: tabID,
            rehydratePhase: .awaitingHydration(tabID: tabID, target: .liveBottom),
            lastRemountKey: nil,
            remountCount: 0,
            layoutPassToken: 42
        )

        XCTAssertEqual(key, AgentTranscriptRehydrateRetryKey(tabID: tabID, presentationRevision: 7, layoutPassToken: 42))
    }

    func testDuplicateRevisionExceededLimitDetachedOrIdleActivationSuppressesRemount() {
        let tabID = UUID()
        let oldSignal = AgentTranscriptRestoreSignal(tabID: nil, bindingsHydrated: false, presentationRevision: 0)
        let newSignal = AgentTranscriptRestoreSignal(tabID: tabID, bindingsHydrated: true, presentationRevision: 3)
        let previousKey = AgentTranscriptRehydrateRetryKey(tabID: tabID, presentationRevision: 3, layoutPassToken: 1)

        XCTAssertNil(AgentTranscriptActivationRepaintRemountPolicy.remountKey(
            oldSignal: oldSignal,
            newSignal: newSignal,
            currentTabID: tabID,
            rehydratePhase: .awaitingLayout(tabID: tabID, presentationRevision: 3, target: .liveBottom),
            lastRemountKey: previousKey,
            remountCount: 0,
            layoutPassToken: 2
        ))
        XCTAssertNil(AgentTranscriptActivationRepaintRemountPolicy.remountKey(
            oldSignal: oldSignal,
            newSignal: newSignal,
            currentTabID: tabID,
            rehydratePhase: .awaitingLayout(tabID: tabID, presentationRevision: 3, target: .liveBottom),
            lastRemountKey: nil,
            remountCount: AgentTranscriptActivationRepaintRemountPolicy.maximumRemountsPerActivation,
            layoutPassToken: 2
        ))
        XCTAssertNil(AgentTranscriptActivationRepaintRemountPolicy.remountKey(
            oldSignal: oldSignal,
            newSignal: newSignal,
            currentTabID: tabID,
            rehydratePhase: .awaitingHydration(tabID: tabID, target: .detached(nil)),
            lastRemountKey: nil,
            remountCount: 0,
            layoutPassToken: 0
        ))
        XCTAssertNil(AgentTranscriptActivationRepaintRemountPolicy.remountKey(
            oldSignal: oldSignal,
            newSignal: newSignal,
            currentTabID: tabID,
            rehydratePhase: .idle,
            lastRemountKey: nil,
            remountCount: 0,
            layoutPassToken: 0
        ))
    }
}

/// Pure scroll-policy contracts behind Agent Mode transcript auto-follow, detach and restore.
final class AgentTranscriptScrollPolicyTests: XCTestCase {
    private let referenceDate = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private func runtime(
        isPinnedToLiveBottom: Bool = true,
        isDetachedFromLiveBottom: Bool = false,
        isUserInteractingWithScroll: Bool = false,
        isInteractionBlocked: Bool = false,
        isRehydrateRestoreActive: Bool = false,
        isProgrammaticScrollInFlight: Bool = false,
        canScrollTowardLiveBottom: Bool = false,
        distanceToBottom: CGFloat = 0
    ) -> AgentTranscriptScrollRuntimeState {
        AgentTranscriptScrollRuntimeState(
            armingState: .armed,
            isPinnedToLiveBottom: isPinnedToLiveBottom,
            isDetachedFromLiveBottom: isDetachedFromLiveBottom,
            isUserInteractingWithScroll: isUserInteractingWithScroll,
            isInteractionBlocked: isInteractionBlocked,
            isRehydrateRestoreActive: isRehydrateRestoreActive,
            isProgrammaticScrollInFlight: isProgrammaticScrollInFlight,
            canScrollTowardHistory: true,
            canScrollTowardLiveBottom: canScrollTowardLiveBottom,
            distanceToBottom: distanceToBottom
        )
    }

    private func progress(visibleMinYFrom baseline: CGFloat, to current: CGFloat) -> AgentTranscriptViewportProgress {
        AgentTranscriptViewportProgress(
            baselineDistanceToBottom: 0,
            currentDistanceToBottom: 0,
            baselineVisibleMinY: baseline,
            currentVisibleMinY: current
        )
    }

    private func metrics(
        distanceToBottom: CGFloat = 0,
        visibleMinY: CGFloat = 0,
        contentHeight: CGFloat = 2000,
        viewportHeight: CGFloat = 600
    ) -> AgentTranscriptScrollMetrics {
        AgentTranscriptScrollMetrics(
            distanceToBottom: distanceToBottom,
            visibleMinY: visibleMinY,
            contentHeight: contentHeight,
            viewportHeight: viewportHeight
        )
    }

    // MARK: - AgentTranscriptAutoFollowRearmPolicy

    func testDetachRequiresUserTowardHistoryGestureThatEscapesTheThreshold() {
        let interacting = runtime(isUserInteractingWithScroll: true)
        func shouldDetach(
            _ state: AgentTranscriptScrollRuntimeState,
            intent: DetachedManualScrollDirection = .towardHistory,
            escape: CGFloat,
            suppressGeometry: Bool = false
        ) -> Bool {
            AgentTranscriptAutoFollowRearmPolicy.shouldDetachFromLiveBottom(
                runtime: state,
                latestManualIntent: intent,
                progress: progress(visibleMinYFrom: 1400, to: 1400 - escape),
                minimumViewportEscapeDistance: 24,
                suppressGeometryDetach: suppressGeometry,
                suppressRepinGraceDetach: false
            )
        }

        XCTAssertTrue(shouldDetach(interacting, escape: 24))
        XCTAssertFalse(shouldDetach(interacting, escape: 23), "sub-threshold movement must not detach")
        XCTAssertFalse(shouldDetach(interacting, intent: .towardLiveBottom, escape: 200))
        XCTAssertFalse(shouldDetach(runtime(), escape: 200), "content growth without a gesture never detaches")
        XCTAssertFalse(shouldDetach(interacting, escape: 200, suppressGeometry: true))
    }

    func testIdleTransitionDetachHonorsArmingAndRestoreState() {
        func shouldDetach(
            _ state: AgentTranscriptScrollRuntimeState,
            armed: Bool = true,
            towardHistory: Bool = true
        ) -> Bool {
            AgentTranscriptAutoFollowRearmPolicy.shouldDetachFromLiveBottomAfterRunBecomesIdle(
                runtime: state,
                idleTransitionArmed: armed,
                hasTowardHistoryManualIntent: towardHistory,
                progress: progress(visibleMinYFrom: 900, to: 850),
                minimumEscapeDistance: 6
            )
        }

        XCTAssertTrue(shouldDetach(runtime()))
        XCTAssertFalse(shouldDetach(runtime(), armed: false))
        XCTAssertFalse(shouldDetach(runtime(), towardHistory: false))
        XCTAssertFalse(shouldDetach(runtime(isRehydrateRestoreActive: true)))
        XCTAssertFalse(shouldDetach(runtime(isPinnedToLiveBottom: false, isDetachedFromLiveBottom: true)))
    }

    func testDetachedViewportAtActualBottomForcesRepinOnlyWhenNothingElseMovesIt() {
        let detachedAtBottom = runtime(isPinnedToLiveBottom: false, isDetachedFromLiveBottom: true, distanceToBottom: 1)
        XCTAssertTrue(AgentTranscriptAutoFollowRearmPolicy.shouldForceRepinDetachedAtActualBottom(
            runtime: detachedAtBottom,
            actualBottomDistanceThreshold: 1
        ))
        XCTAssertFalse(AgentTranscriptAutoFollowRearmPolicy.shouldForceRepinDetachedAtActualBottom(
            runtime: runtime(isPinnedToLiveBottom: false, isDetachedFromLiveBottom: true, distanceToBottom: 2),
            actualBottomDistanceThreshold: 1
        ))
        XCTAssertFalse(AgentTranscriptAutoFollowRearmPolicy.shouldForceRepinDetachedAtActualBottom(
            runtime: runtime(
                isPinnedToLiveBottom: false,
                isDetachedFromLiveBottom: true,
                isProgrammaticScrollInFlight: true,
                distanceToBottom: 0
            ),
            actualBottomDistanceThreshold: 1
        ))
        XCTAssertFalse(AgentTranscriptAutoFollowRearmPolicy.shouldForceRepinDetachedAtActualBottom(
            runtime: runtime(
                isPinnedToLiveBottom: false,
                isDetachedFromLiveBottom: true,
                canScrollTowardLiveBottom: true,
                distanceToBottom: 0
            ),
            actualBottomDistanceThreshold: 1
        ))
    }

    // MARK: - AgentTranscriptScrollProgressPolicy / UserScrollIntentResolver

    func testManualScrollDistanceDeltaIgnoresRelayout() {
        let before = metrics(distanceToBottom: 100)
        XCTAssertEqual(
            AgentTranscriptScrollProgressPolicy.effectiveDistanceDeltaForManualScroll(
                oldMetrics: before,
                newMetrics: metrics(distanceToBottom: 160),
                layoutMutationThreshold: 2
            ),
            60
        )
        XCTAssertEqual(
            AgentTranscriptScrollProgressPolicy.effectiveDistanceDeltaForManualScroll(
                oldMetrics: before,
                newMetrics: metrics(distanceToBottom: 400, contentHeight: 2300),
                layoutMutationThreshold: 2
            ),
            0,
            "content growth must not read as a manual scroll toward history"
        )
        XCTAssertEqual(
            AgentTranscriptScrollProgressPolicy.effectiveDistanceDeltaForManualScroll(
                oldMetrics: before,
                newMetrics: metrics(distanceToBottom: 130, viewportHeight: 570),
                layoutMutationThreshold: 2
            ),
            0
        )
    }

    func testIntentResolverDirectionsAndPinnedDistanceGrowthGuard() {
        XCTAssertEqual(
            AgentTranscriptUserScrollIntentResolver.resolve(distanceDelta: 24, visibleMinYDelta: 0, distanceThreshold: 24, visibleMinYThreshold: 12),
            .towardHistory
        )
        XCTAssertEqual(
            AgentTranscriptUserScrollIntentResolver.resolve(distanceDelta: 0, visibleMinYDelta: 12, distanceThreshold: 24, visibleMinYThreshold: 12),
            .towardLiveBottom
        )
        XCTAssertEqual(
            AgentTranscriptUserScrollIntentResolver.resolve(distanceDelta: 23, visibleMinYDelta: -11, distanceThreshold: 24, visibleMinYThreshold: 12),
            .unknown
        )
        // While pinned, distance growth alone (streaming content) is never upward intent.
        XCTAssertEqual(
            AgentTranscriptUserScrollIntentResolver.resolvePinnedLiveBottomFollowIntent(
                distanceDelta: 500,
                visibleMinYDelta: 0,
                distanceThreshold: 24,
                visibleMinYThreshold: 12
            ),
            .unknown
        )
        XCTAssertEqual(
            AgentTranscriptUserScrollIntentResolver.resolvePinnedLiveBottomFollowIntent(
                distanceDelta: 0,
                visibleMinYDelta: -12,
                distanceThreshold: 24,
                visibleMinYThreshold: 12
            ),
            .towardHistory
        )
        XCTAssertEqual(AgentTranscriptUserScrollIntentResolver.resolve(verticalVelocity: 0.5), .unknown)
        XCTAssertEqual(AgentTranscriptUserScrollIntentResolver.resolve(verticalVelocity: 3), .towardHistory)
        XCTAssertEqual(AgentTranscriptUserScrollIntentResolver.resolve(verticalVelocity: -3), .towardLiveBottom)
        XCTAssertEqual(
            AgentTranscriptUserScrollIntentResolver.resolveFromCumulativeViewportMovement(visibleMinYDelta: -6, visibleMinYThreshold: 6),
            .towardHistory
        )
    }

    func testMeaningfulManualProgressUsesViewportOriginInTheIntendedDirection() {
        let movedUp = progress(visibleMinYFrom: 1000, to: 990)
        XCTAssertTrue(AgentTranscriptScrollProgressPolicy.hasMeaningfulManualProgress(
            direction: .towardHistory,
            progress: movedUp,
            distanceThreshold: 8,
            visibleMinYThreshold: 6
        ))
        XCTAssertFalse(AgentTranscriptScrollProgressPolicy.hasMeaningfulManualProgress(
            direction: .towardLiveBottom,
            progress: movedUp,
            distanceThreshold: 8,
            visibleMinYThreshold: 6
        ))
        XCTAssertTrue(AgentTranscriptScrollProgressPolicy.hasMeaningfulManualProgress(
            direction: .unknown,
            progress: movedUp,
            distanceThreshold: 8,
            visibleMinYThreshold: 6
        ))
        XCTAssertFalse(AgentTranscriptScrollProgressPolicy.hasTowardHistoryViewportEscape(
            progress: movedUp,
            visibleMinYThreshold: 0
        ), "a zero threshold disables escape detection")
    }

    // MARK: - AgentTranscriptRehydrateRestoreLayoutPolicy

    func testOnlyTheCurrentLiveBottomRestoreAnchorsSizeChanges() {
        let tab = UUID()
        let live = AgentTranscriptRehydrateRestorePhase.driving(tabID: tab, presentationRevision: 1, target: .liveBottom)
        func holds(_ phase: AgentTranscriptRehydrateRestorePhase, token: UInt64? = 4, scrolling: Bool = false) -> Bool {
            AgentTranscriptRehydrateRestoreLayoutPolicy.holdsBottomDuringResize(
                phase: phase, requestToken: token, layoutPassToken: 4, isUserScrolling: scrolling
            )
        }
        XCTAssertTrue(holds(live))
        XCTAssertFalse(holds(live, token: nil))
        XCTAssertFalse(holds(live, token: 3))
        XCTAssertFalse(holds(live, scrolling: true))
        XCTAssertFalse(holds(.driving(tabID: tab, presentationRevision: 1, target: .detached(nil))))
        XCTAssertFalse(holds(.awaitingLayout(tabID: tab, presentationRevision: 1, target: .liveBottom)))
        XCTAssertFalse(holds(.idle))
    }

    func testLiveBottomRestoreCompletesOnlyForTheCurrentLayoutPassAtTheBottom() {
        let tabID = UUID()
        let sampleKey = AgentTranscriptRehydrateRetryKey(tabID: tabID, presentationRevision: 4, layoutPassToken: 9)
        func canComplete(revision: Int = 4, token: UInt64 = 9, nearBottom: Bool = true) -> Bool {
            AgentTranscriptRehydrateRestoreLayoutPolicy.canCompleteLiveBottomRestore(
                currentLayoutSampleKey: sampleKey,
                tabID: tabID,
                presentationRevision: revision,
                layoutPassToken: token,
                isNearBottom: nearBottom
            )
        }

        XCTAssertTrue(canComplete())
        XCTAssertFalse(canComplete(nearBottom: false))
        XCTAssertFalse(canComplete(revision: 5), "a newer presentation needs its own layout sample")
        XCTAssertFalse(canComplete(token: 10), "a stale layout pass must not complete the restore")
        XCTAssertFalse(AgentTranscriptRehydrateRestoreLayoutPolicy.hasValidLayoutSample(metrics(viewportHeight: 0)))
        XCTAssertTrue(AgentTranscriptRehydrateRestoreLayoutPolicy.hasValidLayoutSample(metrics(viewportHeight: 1)))
    }

    // MARK: - AgentTranscriptPinnedBottomProtectionPolicy

    func testPinnedBottomProtectionArmsOnlyForUndisturbedPinnedSettles() {
        XCTAssertTrue(AgentTranscriptPinnedBottomProtectionPolicy.shouldArmOnBottomSettle(
            runtime: runtime(distanceToBottom: 24),
            nearBottomThreshold: 24
        ))
        XCTAssertFalse(AgentTranscriptPinnedBottomProtectionPolicy.shouldArmOnBottomSettle(
            runtime: runtime(distanceToBottom: 25),
            nearBottomThreshold: 24
        ))
        XCTAssertFalse(AgentTranscriptPinnedBottomProtectionPolicy.shouldArmOnBottomSettle(
            runtime: runtime(isUserInteractingWithScroll: true),
            nearBottomThreshold: 24
        ))
        XCTAssertFalse(AgentTranscriptPinnedBottomProtectionPolicy.shouldArmOnBottomSettle(
            runtime: runtime(isInteractionBlocked: true),
            nearBottomThreshold: 24
        ))
        XCTAssertTrue(AgentTranscriptPinnedBottomProtectionPolicy.shouldRemainActiveAfterSmoothSendCompletion(
            runtime: runtime(distanceToBottom: 400)
        ))
        XCTAssertFalse(AgentTranscriptPinnedBottomProtectionPolicy.shouldRemainActiveAfterSmoothSendCompletion(
            runtime: runtime(isPinnedToLiveBottom: false, isDetachedFromLiveBottom: true)
        ))
        XCTAssertTrue(AgentTranscriptPinnedBottomProtectionPolicy.shouldPreserveLastResolvedScrollView(
            hasExistingScrollView: true,
            hasNewlyResolvedScrollView: false
        ))
        XCTAssertFalse(AgentTranscriptPinnedBottomProtectionPolicy.shouldPreserveLastResolvedScrollView(
            hasExistingScrollView: true,
            hasNewlyResolvedScrollView: true
        ))
    }

    // MARK: - AgentTranscriptBottomScrollOutcomeLayoutPolicy

    func testBottomScrollOutcomeWaitsForLayoutToGoQuiet() {
        let base = metrics()
        XCTAssertFalse(AgentTranscriptBottomScrollOutcomeLayoutPolicy.hasMaterialLayoutMutation(
            oldMetrics: base,
            newMetrics: metrics(distanceToBottom: 300, contentHeight: 2001.9),
            contentHeightThreshold: 2,
            viewportHeightThreshold: 2
        ), "offset-only movement is not a layout mutation")
        XCTAssertTrue(AgentTranscriptBottomScrollOutcomeLayoutPolicy.hasMaterialLayoutMutation(
            oldMetrics: base,
            newMetrics: metrics(contentHeight: 2002),
            contentHeightThreshold: 2,
            viewportHeightThreshold: 2
        ))
        XCTAssertTrue(AgentTranscriptBottomScrollOutcomeLayoutPolicy.hasMaterialLayoutMutation(
            oldMetrics: base,
            newMetrics: metrics(viewportHeight: 598),
            contentHeightThreshold: 2,
            viewportHeightThreshold: 2
        ))

        let mutationAt = referenceDate
        XCTAssertNil(AgentTranscriptBottomScrollOutcomeLayoutPolicy.remainingQuietDelay(
            lastLayoutMutationAt: nil,
            now: mutationAt,
            quietPeriod: 0.12
        ))
        let remaining = AgentTranscriptBottomScrollOutcomeLayoutPolicy.remainingQuietDelay(
            lastLayoutMutationAt: mutationAt,
            now: mutationAt.addingTimeInterval(0.05),
            quietPeriod: 0.12
        )
        XCTAssertEqual(try XCTUnwrap(remaining), 0.07, accuracy: 0.0001)
        XCTAssertNil(AgentTranscriptBottomScrollOutcomeLayoutPolicy.remainingQuietDelay(
            lastLayoutMutationAt: mutationAt,
            now: mutationAt.addingTimeInterval(0.13),
            quietPeriod: 0.12
        ))
    }

    // MARK: - AgentTranscriptIdleBoundaryProgressResolver

    func testIdleBoundaryProgressUsesActiveOrFreshCompletedSessionOnly() throws {
        let baseline = metrics(distanceToBottom: 0, visibleMinY: 1400)
        let active = AgentTranscriptUserScrollSession(
            startedAt: referenceDate,
            baselineMetrics: baseline,
            latestMetrics: metrics(distanceToBottom: 80, visibleMinY: 1320),
            latestIntent: .towardHistory,
            lastIntentAt: referenceDate,
            observedProgress: true
        )
        let fromActive = try XCTUnwrap(AgentTranscriptIdleBoundaryProgressResolver.resolve(
            activeSession: active,
            lastCompletedSession: nil,
            currentMetrics: metrics(distanceToBottom: 40, visibleMinY: 1360),
            now: referenceDate,
            freshnessWindow: 1.2
        ))
        XCTAssertTrue(fromActive.hasTowardHistoryManualIntent)
        // The furthest-from-bottom observation wins so a settling bounce cannot erase intent.
        XCTAssertEqual(fromActive.progress.currentDistanceToBottom, 80)
        XCTAssertEqual(fromActive.progress.currentVisibleMinY, 1320)

        let completed = AgentTranscriptCompletedUserScrollSession(
            startedAt: referenceDate,
            endedAt: referenceDate,
            baselineMetrics: baseline,
            finalMetrics: metrics(distanceToBottom: 60, visibleMinY: 1340),
            latestIntent: .towardLiveBottom,
            observedProgress: true
        )
        let fresh = try XCTUnwrap(AgentTranscriptIdleBoundaryProgressResolver.resolve(
            activeSession: nil,
            lastCompletedSession: completed,
            currentMetrics: metrics(distanceToBottom: 10, visibleMinY: 1390),
            now: referenceDate.addingTimeInterval(1.1),
            freshnessWindow: 1.2
        ))
        XCTAssertFalse(fresh.hasTowardHistoryManualIntent)
        XCTAssertEqual(fresh.progress.currentVisibleMinY, 1340)

        XCTAssertNil(AgentTranscriptIdleBoundaryProgressResolver.resolve(
            activeSession: nil,
            lastCompletedSession: completed,
            currentMetrics: baseline,
            now: referenceDate.addingTimeInterval(1.3),
            freshnessWindow: 1.2
        ), "stale completed gestures must not detach at the idle boundary")
    }

    // MARK: - AgentTranscriptManualDetachOverridePolicy

    func testManualDetachOverrideIsActiveStrictlyBeforeItsDeadline() {
        let until = referenceDate.addingTimeInterval(0.75)
        XCTAssertTrue(AgentTranscriptManualDetachOverridePolicy.isActive(until: until, now: referenceDate))
        XCTAssertFalse(AgentTranscriptManualDetachOverridePolicy.isActive(until: until, now: until))
        XCTAssertFalse(AgentTranscriptManualDetachOverridePolicy.isActive(until: nil, now: referenceDate))
        XCTAssertTrue(AgentTranscriptManualDetachOverridePolicy.shouldSuppressActualBottomRepin(until: until, now: referenceDate))
        XCTAssertTrue(AgentTranscriptManualDetachOverridePolicy.shouldSuppressDetachedRevisionImmediateRepin(until: until, now: referenceDate))
        XCTAssertFalse(AgentTranscriptManualDetachOverridePolicy.shouldSuppressGeometryRepin(until: until, now: until.addingTimeInterval(0.01)))
    }
}

#if DEBUG
    /// Stress-harness reading telemetry: position shifts while reading and frame-interval percentiles.
    final class AgentChatStressReadingTelemetryTests: XCTestCase {
        private let steadyReading = AgentChatStressReadingPositionTracker.Context(
            isDetachedReading: true,
            hasUserScrollInput: false,
            isProgrammaticScrollInFlight: false
        )

        func testShiftIsCountedOnlyForSteadyReadingMovementBeyondOnePoint() {
            var tracker = AgentChatStressReadingPositionTracker()
            tracker.refreshAnchor(
                frames: [
                    "above": CGRect(x: 0, y: -300, width: 10, height: 200), // fully above the viewport
                    "top": CGRect(x: 0, y: -40, width: 10, height: 200),
                    "next": CGRect(x: 0, y: 172, width: 10, height: 200)
                ],
                context: steadyReading
            )
            XCTAssertEqual(tracker.anchorBlockID, "top")

            XCTAssertNil(tracker.recordFrame(blockID: "next", minY: 400, context: steadyReading), "non-anchor rows are ignored")
            XCTAssertNil(tracker.recordFrame(blockID: "top", minY: -39.5, context: steadyReading), "sub-point jitter is ignored")
            XCTAssertEqual(tracker.recordFrame(blockID: "top", minY: 80, context: steadyReading), 119.5)

            var userScrolling = steadyReading
            userScrolling.hasUserScrollInput = true
            XCTAssertNil(tracker.recordFrame(blockID: "top", minY: 300, context: userScrolling), "user scrolling rebaselines")
            var following = steadyReading
            following.isDetachedReading = false
            XCTAssertNil(tracker.recordFrame(blockID: "top", minY: 10, context: following))

            XCTAssertEqual(tracker.positionShiftWhileReadingCount, 1)
            XCTAssertEqual(tracker.maxPositionShiftWhileReading, 119.5)
        }

        func testAnchorIsKeptWhileSteadyReadingAndReselectedOtherwise() {
            var tracker = AgentChatStressReadingPositionTracker()
            let frames: [String: CGRect] = [
                "a": CGRect(x: 0, y: -10, width: 10, height: 100),
                "b": CGRect(x: 0, y: 90, width: 10, height: 100)
            ]
            tracker.refreshAnchor(frames: frames, context: steadyReading)
            XCTAssertEqual(tracker.anchorBlockID, "a")

            // Content shifted so "b" is now topmost; steady reading keeps measuring "a".
            let shifted: [String: CGRect] = [
                "a": CGRect(x: 0, y: 200, width: 10, height: 100),
                "b": CGRect(x: 0, y: -50, width: 10, height: 100)
            ]
            tracker.refreshAnchor(frames: shifted, context: steadyReading)
            XCTAssertEqual(tracker.anchorBlockID, "a")

            var userScrolling = steadyReading
            userScrolling.hasUserScrollInput = true
            tracker.refreshAnchor(frames: shifted, context: userScrolling)
            XCTAssertEqual(tracker.anchorBlockID, "b")
            XCTAssertEqual(tracker.anchorMinY, -50)
        }

        @MainActor
        func testProbeWindowTransitionBreaksFrameSequenceWithoutDiscardingSamples() throws {
            let sampler = AgentChatStressFrameIntervalSampler()
            let probe = AgentChatStressFrameProbeNSView(sampler: sampler)
            sampler.setCollecting(true)
            sampler.recordDisplayFrame(timestamp: 1)
            sampler.recordDisplayFrame(timestamp: 1.016)
            let referenceDate = Date(timeIntervalSince1970: 100)
            XCTAssertEqual(sampler.currentSummary(now: referenceDate)?.sampleCount, 1)

            // Exercise the window lifecycle hook without opening a window. Collection stays on,
            // but the first frame after the probe's hiatus establishes a fresh baseline.
            probe.viewDidMoveToWindow()
            sampler.recordDisplayFrame(timestamp: 31)
            sampler.recordDisplayFrame(timestamp: 31.016)
            let summary = try XCTUnwrap(sampler.currentSummary(now: referenceDate.addingTimeInterval(1)))
            XCTAssertTrue(sampler.isCollecting)
            XCTAssertEqual(summary.sampleCount, 2)
            XCTAssertEqual(summary.p99MS, 16, accuracy: 0.001)
        }

        func testFrameIntervalPercentilesUseNearestRankOverTheRingBuffer() throws {
            var recorder = AgentChatStressFrameIntervalRecorder(capacity: 100)
            var timestamp: CFTimeInterval = 10
            recorder.recordFrame(at: timestamp) // baseline only
            for index in 1 ... 100 {
                timestamp += Double(index) / 1000 // intervals 1ms...100ms
                recorder.recordFrame(at: timestamp)
            }
            let summary = try XCTUnwrap(recorder.summary())
            XCTAssertEqual(summary.sampleCount, 100)
            XCTAssertEqual(summary.p50MS, 50, accuracy: 0.001)
            XCTAssertEqual(summary.p95MS, 95, accuracy: 0.001)
            XCTAssertEqual(summary.p99MS, 99, accuracy: 0.001)

            // A pause in collection must not be recorded as one huge frame.
            recorder.breakSequence()
            recorder.recordFrame(at: timestamp + 30)
            XCTAssertEqual(recorder.sampleCount, 100)

            // Ring buffer: 100 further 16ms frames evict every earlier interval.
            timestamp += 30
            for _ in 0 ..< 100 {
                timestamp += 0.016
                recorder.recordFrame(at: timestamp)
            }
            let steady = try XCTUnwrap(recorder.summary())
            XCTAssertEqual(steady.sampleCount, 100)
            XCTAssertEqual(steady.p99MS, 16, accuracy: 0.01)
        }
    }
#endif

private extension View {
    /// Match the modern transcript's size-change behavior while still
    /// starting at the top so the test has to traverse the lazy history.
    @ViewBuilder
    func hostedRestoreAnchor(_ restoring: Bool) -> some View {
        if #available(macOS 15.0, *) {
            defaultScrollAnchor(restoring ? .bottom : nil, for: .sizeChanges)
        } else {
            self
        }
    }
}

@MainActor
final class AgentTranscriptBottomRevealTests: XCTestCase {
    func testProgrammaticScrollDoesNotSettleUntilDeferredCompletion() async {
        let gate = ProgrammaticScrollGate()
        let ready = expectation(description: "Request admitted")
        let settled = expectation(description: "Final action settled")
        var complete: (() -> Void)?
        gate.schedule(after: 0, settleAfter: 0, onSettled: { settled.fulfill() }, deferredAction: {
            complete = $0
            ready.fulfill()
        })
        await fulfillment(of: [ready], timeout: 1)
        XCTAssertTrue(gate.isInFlight)
        complete?()
        complete?()
        await fulfillment(of: [settled], timeout: 1)
        XCTAssertFalse(gate.isInFlight)
    }

    func testCancelledCompletionCannotSettleReplacement() async {
        let gate = ProgrammaticScrollGate()
        let admitted = expectation(description: "First request admitted")
        var stale: (() -> Void)?
        var staleSettlements = 0
        gate.schedule(after: 0, settleAfter: 0, onSettled: { staleSettlements += 1 }, deferredAction: {
            stale = $0
            admitted.fulfill()
        })
        await fulfillment(of: [admitted], timeout: 1)
        gate.cancel()
        XCTAssertFalse(gate.isInFlight)
        stale?()
        let replacement = expectation(description: "Replacement settled")
        gate.schedule(after: 0, settleAfter: 0, onSettled: { replacement.fulfill() }, deferredAction: { finish in
            stale?()
            finish()
        })
        await fulfillment(of: [replacement], timeout: 1)
        XCTAssertEqual(staleSettlements, 0)
        XCTAssertFalse(gate.isInFlight)
    }

    func testBlockerDismissedRevealRejectsRevisionAdvanceBeforeEitherMove() {
        let dismissed = AgentTranscriptScrollIntent.bottom(animated: false, reason: .blockerDismissed)
        let fence = TranscriptBottomRevealRevisionFence(revision: 10, allowsRevisionMismatch: dismissed.allowsRevisionMismatch)
        XCTAssertTrue(fence.permits(10))
        XCTAssertFalse(fence.permits(11))

        let streaming = AgentTranscriptScrollIntent.bottom(animated: false, reason: .transcriptChangeWhilePinned)
        let followingFence = TranscriptBottomRevealRevisionFence(revision: 10, allowsRevisionMismatch: streaming.allowsRevisionMismatch)
        XCTAssertTrue(followingFence.permits(11))
    }

    func testFrameMustIntersectCurrentViewport() {
        let requestID = UUID()
        let viewport = CGSize(width: 620, height: 470)
        for frame in [CGRect.zero, CGRect(x: 0, y: 471, width: 100, height: 20), CGRect(x: 621, y: 0, width: 30, height: 20)] {
            XCTAssertFalse(TranscriptBottomRevealFrame(requestID: requestID, presentationRevision: 0, frame: frame).isVisible(in: viewport))
        }
        XCTAssertTrue(TranscriptBottomRevealFrame(requestID: requestID, presentationRevision: 0, frame: CGRect(x: 0, y: 465, width: 90, height: 20)).isVisible(in: viewport))
    }

    func testSettledRestoreRetryIsBoundedByLayoutPassAndStreamingBudget() {
        let tabID = UUID()
        func key(_ revision: Int, pass: UInt64 = 1) -> AgentTranscriptRehydrateRetryKey {
            AgentTranscriptRehydrateRetryKey(tabID: tabID, presentationRevision: revision, layoutPassToken: pass)
        }
        var state = RehydrateRestoreState()
        XCTAssertTrue(state.claimSettledBottomRetry(for: key(1), isStreaming: false))
        XCTAssertFalse(state.claimSettledBottomRetry(for: key(1), isStreaming: false))
        XCTAssertTrue(state.claimSettledBottomRetry(for: key(1, pass: 2), isStreaming: false))
        XCTAssertTrue(state.claimSettledBottomRetry(for: key(2, pass: 2), isStreaming: false))
        state.reset()
        for revision in 1 ... 4 {
            XCTAssertTrue(state.claimSettledBottomRetry(for: key(revision), isStreaming: true))
        }
        XCTAssertFalse(state.claimSettledBottomRetry(for: key(5), isStreaming: true))
        XCTAssertFalse(state.claimSettledBottomRetry(for: key(4), isStreaming: false))
        state.reset()
        XCTAssertTrue(state.claimSettledBottomRetry(for: key(4), isStreaming: true))
    }

    func testHostedBottomRevealAndDetachedUpdatesAtBothSizes() async throws {
        do {
            for count in [1200, 3000] {
                try await checkHostedReveal(initialCount: count)
            }
        } catch let timeout as HostedLayoutTimeout {
            XCTFail(timeout.description)
        }
    }

    func testHeldFrameFallsBackAtDeadlineAndOnlySettlesOnce() async throws {
        _ = NSApplication.shared
        let feed = Feed(restoredEntries: [])
        let pane = MountedPane(feed: feed)
        defer { pane.close() }
        feed.count = 1200
        try await waitForLayout([pane]) { feed.visibleFrameCount > 0 }
        feed.holdWitness = true
        let started = ContinuousClock.now
        feed.command = .bottom(UUID())
        try await waitForLayout([pane]) { feed.settled == 1 }
        // A busy main actor can process the deadline before the next layout poll.
        // Assert what was true at the first held frame and at the actual finish.
        let held = try XCTUnwrap(feed.firstHeldState)
        XCTAssertTrue(held.inFlight)
        XCTAssertEqual(held.completed, 0)
        let fallback = try XCTUnwrap(feed.deadlineFinish)
        XCTAssertGreaterThanOrEqual(started.duration(to: fallback), Reveal.deadline)
        try XCTUnwrap(feed.heldWitness)()
        XCTAssertEqual(feed.completed, 1)
        XCTAssertFalse(feed.gate.isInFlight)
        XCTAssertNil(feed.requestID)
        let scroll = try XCTUnwrap(Self.scrollView(in: pane.host))
        let doc = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(doc.frame.height - scroll.documentVisibleRect.maxY, 16, accuracy: 2)
    }

    func testRestoreWaitsForRevealPassAndDoesNotReuseAnEstimatedRowAcrossRevisionsOrTargets() {
        var layout = Reveal.RevealLayout()
        let id = UUID()
        let frame = TranscriptBottomRevealFrame(requestID: id, presentationRevision: 4, frame: CGRect(x: 0, y: 1, width: 20, height: 20))
        let row = Reveal.Event.row(frame, viewport: CGSize(width: 100, height: 100))
        XCTAssertEqual(layout.resolve(.finish, for: row, revision: 4), .ignore)
        XCTAssertEqual(layout.resolve(.cancel, for: row, revision: 4), .cancel)
        XCTAssertEqual(layout.resolve(.finish, for: .deadline(UUID()), revision: 4), .finish)
        var moved = layout
        let offscreen = TranscriptBottomRevealFrame(requestID: id, presentationRevision: 4, frame: CGRect(x: 0, y: 120, width: 20, height: 20))
        XCTAssertEqual(moved.resolve(.ignore, for: .row(offscreen, viewport: CGSize(width: 100, height: 100)), revision: 4), .ignore)
        XCTAssertEqual(moved.resolve(.reveal, for: .reveal(id), revision: 4), .reveal)
        var changed = layout
        XCTAssertEqual(changed.resolve(.reveal, for: .reveal(UUID()), revision: 4), .reveal)
        XCTAssertEqual(changed.resolve(.reveal, for: .reveal(id), revision: 5), .reveal)
        XCTAssertEqual(layout.resolve(.reveal, for: .reveal(id), revision: 4), .finish)
        var late = Reveal.RevealLayout()
        XCTAssertEqual(late.resolve(.reveal, for: .reveal(id), revision: 4), .reveal)
        XCTAssertEqual(late.resolve(.finish, for: row, revision: 4), .finish)
    }

    func testRestoreKeepsOnePlacementUntilDeadlineAndCorrectsOnlyMissingOrDisplacedBottom() {
        let request = Reveal(scope: 1, entryID: 10, revisionFence: .init(revision: 4, allowsRevisionMismatch: true))
        let id = request.witnessID
        var layout = Reveal.RevealLayout()
        let deadline = Reveal.Event.deadline(request.id)
        var neverMounted = layout
        XCTAssertEqual(neverMounted.landing(for: deadline, witnessID: id, measuredAtBottom: true, restoring: true), .finish)
        let frame = TranscriptBottomRevealFrame(requestID: id, presentationRevision: 4, frame: .zero)
        XCTAssertEqual(layout.landing(for: .reveal(id), witnessID: id, measuredAtBottom: true, restoring: true), .place)
        XCTAssertEqual(layout.landing(for: .tail(frame), witnessID: id, measuredAtBottom: false, restoring: true), .wait)
        XCTAssertEqual(request.action(for: deadline, scope: 1, entryID: 10, revision: 4, canScroll: false), .cancel)
        XCTAssertEqual(request.action(for: deadline, scope: 2, entryID: 10, revision: 4, canScroll: true), .cancel)
        XCTAssertEqual(layout.landing(for: deadline, witnessID: id, measuredAtBottom: true, restoring: true), .finishInPlace)
        XCTAssertEqual(layout.landing(for: deadline, witnessID: id, measuredAtBottom: false, restoring: true), .finish)
        XCTAssertEqual(layout.landing(for: deadline, witnessID: UUID(), measuredAtBottom: true, restoring: true), .finish)
    }

    func testCancellingJumpAfterPlacementReleasesOnlyItsOwnFollowBlocker() throws {
        let tab = UUID()
        var state = BottomScrollOutcomeState()
        state.prepareForNewPendingOutcome()
        state.pendingOutcome = PendingBottomScrollOutcome(
            tabID: tab, startedAt: .distantPast, baselineDistanceToBottom: 700, source: .explicitBottomAction
        )
        let generation = try XCTUnwrap(state.generation(for: tab, source: .explicitBottomAction))
        XCTAssertNil(state.generation(for: UUID(), source: .explicitBottomAction))
        XCTAssertNil(state.generation(for: tab, source: .pinnedFollowMaintenance))
        XCTAssertNil(state.generation(for: tab, source: nil))
        XCTAssertFalse(state.shouldCancelRevealOutcome(generation: generation, invalidated: false))
        XCTAssertTrue(state.shouldCancelRevealOutcome(generation: generation, invalidated: true))
        state.pendingOutcome?.didExecute = true
        XCTAssertTrue(state.shouldCancelRevealOutcome(generation: generation, invalidated: false))
        XCTAssertTrue(state.shouldCancelRevealOutcome(generation: generation, invalidated: true))
        XCTAssertFalse(state.shouldCancelRevealOutcome(generation: nil, invalidated: true))
        state.prepareForNewPendingOutcome()
        state.pendingOutcome = PendingBottomScrollOutcome(
            tabID: tab, startedAt: .distantPast, baselineDistanceToBottom: 57, source: .explicitBottomAction
        )
        XCTAssertFalse(state.shouldCancelRevealOutcome(generation: generation, invalidated: true))
    }

    func testOrdinaryJumpKeepsTheDeadlineOnlyAfterMovingToALazyRow() {
        var request = Reveal(scope: 1, entryID: 10, revisionFence: .init(revision: 4, allowsRevisionMismatch: true))
        var layout = Reveal.RevealLayout()
        let id = request.witnessID
        let frame = TranscriptBottomRevealFrame(
            requestID: id, presentationRevision: 4, frame: CGRect(x: 0, y: 420, width: 100, height: 50)
        )
        let row = Reveal.Event.row(frame, viewport: Self.viewport)
        let deadline = Reveal.Event.deadline(request.id)
        // An already visible row has no competing scroll and can finish immediately.
        XCTAssertEqual(layout.landing(for: row, witnessID: id, measuredAtBottom: false, restoring: false), .finish)
        XCTAssertEqual(request.action(for: .reveal(id), scope: 1, entryID: 10, revision: 4, canScroll: true), .reveal)
        layout.willMoveToRow(witnessID: id)
        var missingRow = layout
        XCTAssertEqual(missingRow.landing(for: deadline, witnessID: id, measuredAtBottom: false, restoring: false), .finish)
        XCTAssertEqual(request.action(for: row, scope: 1, entryID: 10, revision: 4, canScroll: true), .finish)
        XCTAssertEqual(layout.landing(for: row, witnessID: id, measuredAtBottom: false, restoring: false), .place)
        XCTAssertEqual(layout.landing(for: row, witnessID: id, measuredAtBottom: false, restoring: false), .wait)
        XCTAssertEqual(request.action(for: deadline, scope: 1, entryID: 10, revision: 4, canScroll: false), .cancel)
        XCTAssertEqual(layout.landing(for: deadline, witnessID: id, measuredAtBottom: true, restoring: false), .finishInPlace)
        XCTAssertEqual(layout.landing(for: deadline, witnessID: id, measuredAtBottom: false, restoring: false), .correct)
        XCTAssertTrue(request.retarget(scope: 1, entryID: 11))
        XCTAssertEqual(layout.landing(for: deadline, witnessID: request.witnessID, measuredAtBottom: false, restoring: false), .finish)
    }

    func testUserScrollAfterFirstRestorePlacementCancelsDeadlineCorrection() {
        let request = Reveal(scope: 1, entryID: 10, revisionFence: .init(revision: 4, allowsRevisionMismatch: true))
        let id = request.witnessID
        let tail = TranscriptBottomRevealFrame(requestID: id, presentationRevision: 4, frame: .zero)
        var layout = Reveal.RevealLayout()
        func resolve(_ event: Reveal.Event, userScrolling: Bool) -> Reveal.Action {
            let action = request.action(
                for: event, scope: 1, entryID: 10, revision: 4, canScroll: !userScrolling
            )
            return layout.resolve(action, for: event, revision: 4)
        }
        XCTAssertEqual(resolve(.reveal(id), userScrolling: false), .reveal)
        XCTAssertEqual(resolve(.tail(tail), userScrolling: false), .finish)
        XCTAssertEqual(layout.landing(for: .tail(tail), witnessID: id, measuredAtBottom: false, restoring: true), .place)
        // A fresh geometry change after this point belongs to the user.
        XCTAssertEqual(resolve(.deadline(request.id), userScrolling: true), .cancel)
    }

    func testRevealPolicyRejectsStaleScopeAndRetargetsWithoutRestartingDeadline() {
        var reveal = Reveal(scope: 1, entryID: 10, revisionFence: .init(revision: 4, allowsRevisionMismatch: true))
        let oldWitness = reveal.witnessID
        let id = reveal.id
        XCTAssertTrue(reveal.retarget(scope: 1, entryID: 11))
        XCTAssertEqual(reveal.id, id)
        XCTAssertEqual(reveal.action(for: .reveal(oldWitness), scope: 1, entryID: 11, revision: 5, canScroll: true), .ignore)
        XCTAssertEqual(reveal.action(for: .deadline(id), scope: 2, entryID: 11, revision: 5, canScroll: true), .cancel)
        XCTAssertEqual(reveal.action(for: .deadline(id), scope: 1, entryID: 11, revision: 5, canScroll: false), .cancel)
        XCTAssertEqual(reveal.action(for: .deadline(id), scope: 1, entryID: 11, revision: 5, canScroll: true), .finish)
        let tail = TranscriptBottomRevealFrame(requestID: reveal.witnessID, presentationRevision: 5, frame: CGRect(x: 0, y: -10, width: 20, height: 20))
        XCTAssertEqual(reveal.action(for: .tail(tail), scope: 1, entryID: 11, revision: 5, canScroll: true), .finish)
    }

    func testScrollAwayCancelsHostedRevealBeforeLateWitness() async throws {
        try await checkInterruptedReveal(remount: false)
    }

    func testRemountCancelsHostedRevealBeforeLateWitness() async throws {
        try await checkInterruptedReveal(remount: true)
    }

    func testInterruptedRestoresIgnoreLateRowsAndDeadlines() async throws {
        try await checkInterruptedReveal(remount: false, restore: true)
        try await checkInterruptedReveal(remount: true, restore: true)
    }

    func testCancellingAfterPlacementPreventsRestoreSettlementAndCorrection() async throws {
        _ = NSApplication.shared
        let feed = Feed(restoredEntries: [])
        let pane = MountedPane(feed: feed)
        feed.isRestoring = true
        defer { pane.close() }
        feed.count = 1200
        try await waitForLayout([pane]) { feed.visibleFrameCount > 0 }
        feed.holdDeadline = true
        feed.holdWitness = true
        feed.command = .bottom(UUID())
        try await waitForLayout([pane]) { feed.heldDeadline != nil }

        // Deliver the deadline and interrupt on the same main-actor turn,
        // after the placement but before its settlement callback can run.
        let deliver = try XCTUnwrap(feed.heldDeadline)
        feed.heldDeadline = nil
        deliver()
        XCTAssertEqual(feed.completed, 1)
        XCTAssertTrue(feed.gate.isInFlight)
        feed.cancelReveal()
        XCTAssertFalse(feed.gate.isInFlight)
        let drained = expectation(description: "Past the scheduled restore settlement")
        let intent = AgentTranscriptScrollIntent.bottom(animated: false, reason: .sessionSwitchRestore)
        DispatchQueue.main.asyncAfter(deadline: .now() + intent.settleDelay) { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 5)
        XCTAssertEqual(feed.settled, 0)
        XCTAssertTrue(feed.corrections.isEmpty)
        XCTAssertNil(feed.requestID)
    }

    private func checkInterruptedReveal(remount: Bool, restore: Bool = false) async throws {
        _ = NSApplication.shared
        let feed = Feed(restoredEntries: [])
        let pane = MountedPane(feed: feed)
        if restore { feed.isRestoring = true }
        defer { pane.close() }
        feed.count = 1200
        try await waitForLayout([pane]) { feed.visibleFrameCount > 0 }
        feed.holdWitness = true
        feed.holdDeadline = true
        feed.command = .bottom(UUID())
        try await waitForLayout([pane]) { feed.heldWitness != nil && feed.heldDeadline != nil }
        XCTAssertTrue(feed.gate.isInFlight)
        let late = try XCTUnwrap(feed.heldWitness)
        let deadline = try XCTUnwrap(feed.heldDeadline)
        feed.heldWitness = nil
        feed.heldDeadline = nil

        let before = try XCTUnwrap(Self.scrollView(in: pane.host))
        if remount {
            feed.mount += 1
        } else {
            let clip = before.contentView
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: clip.bounds.minY - 700))
            before.reflectScrolledClipView(clip)
            // An unordered AppKit host does not deliver a SwiftUI user scroll phase.
            // Send the interruption at the same admission/cancellation seam.
            feed.command = .idle
        }
        try await waitForLayout([pane]) {
            !feed.gate.isInFlight && (!remount || Self.scrollView(in: pane.host) !== before)
        }
        let active = try XCTUnwrap(Self.scrollView(in: pane.host))
        // The lazy stack can correct its estimated document extent after a native scroll.
        // Sample the settled clip, not the provisional offset from the cancellation pass.
        var stablePasses = 0
        var origin = active.documentVisibleRect.minY
        try await waitForLayout([pane]) {
            let next = active.documentVisibleRect.minY
            stablePasses = abs(next - origin) < 1 ? stablePasses + 1 : 0
            origin = next
            return stablePasses == 3
        }
        let document = try XCTUnwrap(active.documentView)
        // The sentinel lands at the 16-point padding. Leave a clear gap to detect a jump,
        // without assuming the estimated document's extent survives the native scroll.
        XCTAssertGreaterThan(document.frame.height - active.documentVisibleRect.maxY, 32)
        late()
        deadline()
        for _ in 0 ..< 3 {
            pane.host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(12))
        }
        XCTAssertEqual(active.documentVisibleRect.minY, origin, accuracy: 1)
        XCTAssertNil(feed.requestID)
        XCTAssertFalse(feed.gate.isInFlight)
        XCTAssertEqual(feed.completed, 0)
        XCTAssertEqual(feed.settled, 0)
        XCTAssertTrue(feed.corrections.isEmpty)
    }

    func testRestoredCompactedTranscriptWithResidentChatContexts() async throws {
        let items: [AgentChatItem] = (2940 ..< 3000).flatMap { turn in
            [
                .user("Request \(turn)", sequenceIndex: 2 * turn),
                .assistant("Conclusion \(turn)", sequenceIndex: 2 * turn + 1)
            ]
        }
        let archived = (0 ..< 2940).map { turn in
            let time = Date(timeIntervalSince1970: Double(turn))
            return AgentTranscriptTurn(
                retentionTier: .archived,
                summary: .init(
                    requestText: "Request \(turn)", conclusionText: "Conclusion \(turn)",
                    compactConclusionText: nil, middleSummaryText: nil, toolCount: 0,
                    notableToolNames: [], keyPaths: [], compactedActivityCount: 1, hadWarning: false, hadError: false
                ),
                terminalState: .completed, startedAt: time, lastActivityAt: time, completedAt: time
            )
        }
        // Restore a saved compacted prefix, rather than benchmarking initial compaction of 3,000 full turns.
        var compacted = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed)
        compacted.turns.insert(contentsOf: archived, at: 0)
        compacted.compactionFrontier = try .init(frozenPrefixTurnCount: archived.count, lastFrozenTurnID: XCTUnwrap(archived.last?.id))
        let restored = try JSONDecoder().decode(AgentTranscript.self, from: JSONEncoder().encode(compacted))
        XCTAssertEqual(restored.turns.count, 3000)
        XCTAssertTrue(restored.turns.contains { $0.retentionTier != .full })

        _ = NSApplication.shared
        // Retain 300 sessions while the selected transcript in each hidden window is laid out.
        let contexts = (0 ..< 35).map { context in
            stride(from: context, to: 300, by: 35).map { _ in AgentModeViewModel.TabSession(tabID: UUID()) }
        }
        XCTAssertEqual(contexts.flatMap(\.self).count, 300)
        let built = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
            from: restored, sourceItems: AgentTranscriptIO.workingSourceItems(from: restored),
            selectedAgent: .codexExec, previousPerformanceSnapshot: .empty,
            isCompressedHistoryRevealed: true, isColdLoad: true
        )
        let entries = AgentTranscriptRenderEntries(blocks: built.projection.archivedBlocks + built.projection.workingBlocks).entries
        XCTAssertFalse(entries.isEmpty)
        let panes = contexts.indices.map { index in
            MountedPane(feed: Feed(restoredEntries: index == 0 ? entries : []))
        }
        defer { panes.forEach { $0.close() } }
        for (index, pane) in panes.enumerated() {
            pane.feed.count = index == 0 ? entries.count : 10 + index
        }
        try await waitForLayout(panes) { panes.allSatisfy { $0.feed.visibleFrameCount > 0 } }
        for pane in panes {
            pane.feed.command = .bottom(UUID())
        }
        try await waitForLayout(panes) { panes.allSatisfy { $0.feed.settled == 1 } }
        for pane in panes {
            XCTAssertGreaterThan(pane.feed.visibleFrameCount, 0)
            XCTAssertFalse(pane.feed.gate.isInFlight)
            XCTAssertFalse(pane.window.isVisible)
        }
        for wave in 1 ... 8 {
            for pane in panes {
                pane.feed.revision += 1
                if wave.isMultiple(of: 2) { pane.feed.count += 1 }
                pane.feed.command = .bottom(UUID())
            }
            try await waitForLayout(panes) { panes.allSatisfy { $0.feed.settled == wave + 1 } }
        }
        withExtendedLifetime(contexts) {}
    }

    private typealias Reveal = TranscriptBottomReveal<Int, Int>
    private nonisolated static let viewport = CGSize(width: 620, height: 470)

    private func checkHostedReveal(
        initialCount: Int, restoredEntries: [AgentTranscriptRenderEntries.Entry] = [], checkDetached: Bool = true
    ) async throws {
        _ = NSApplication.shared
        let feed = Feed(restoredEntries: restoredEntries)
        let pane = MountedPane(feed: feed)
        // Exercise the same two-stage landing as a restored transcript. The
        // preliminary move can expose the last row while hiding the footer.
        feed.isRestoring = true
        defer { pane.close() }

        let viewport = CGRect(origin: .zero, size: Self.viewport)
        func firstRowIsVisible() -> Bool {
            guard let position = pane.scrollPosition, position.topGap <= 18,
                  let first = feed.frames[0] else { return false }
            return first.intersects(viewport)
        }

        func waitForPhase(_ phase: String, until ready: () -> Bool) async throws {
            try await waitForLayout([pane], details: {
                let position = pane.scrollPosition
                return """
                \(initialCount) initial rows, \(phase). Count \(feed.count), revision \(feed.revision), \
                admitted \(String(describing: feed.admittedBottomCommandID)), pending \(String(describing: feed.requestID)), \
                completed \(feed.completed), settled \(feed.settled), in flight \(feed.gate.isInFlight), \
                placements \(feed.placements), \
                visible rows \(feed.frames.filter { $0.value.intersects(viewport) }.keys.sorted()), \
                top gap \(String(describing: position?.topGap)), \
                bottom gap \(String(describing: position?.bottomGap)), visible rect \(String(describing: position?.visible)).
                """
            }, until: ready)
        }

        func checkBottom(step: Int) async throws {
            let commandID = UUID()
            feed.command = .bottom(commandID)
            var stablePasses = 0
            try await waitForPhase("settle bottom reveal \(step), command \(commandID)") {
                let gapMatches = pane.scrollPosition.map { abs($0.bottomGap - 16) <= 2 } ?? false
                let landed = gapMatches && feed.admittedBottomCommandID == commandID
                    && feed.settled >= step + 1 && !feed.gate.isInFlight && feed.visibleFrameCount > 0
                stablePasses = landed ? stablePasses + 1 : 0
                return stablePasses == 3
            }
            if feed.isRestoring {
                XCTAssertNotNil(feed.deadlineFinish, "A restore must keep the deadline through the initial placement")
            }
            XCTAssertEqual(feed.completed, step + 1, "Unexpected scroll count at \(initialCount) rows, step \(step)")
            XCTAssertEqual(feed.settled, step + 1)
            XCTAssertEqual(Set(feed.corrections).count, feed.corrections.count, "At most one correction per restore")
            XCTAssertEqual(feed.correctionsCompleted, feed.corrections.count)
            XCTAssertEqual(feed.correctionsSettled, feed.corrections.count)
            if !feed.isRestoring {
                XCTAssertFalse(feed.corrections.contains(commandID), "Ordinary jumps must land without a restore correction")
            }
            XCTAssertEqual(try XCTUnwrap(pane.scrollPosition).bottomGap, 16, accuracy: 2)
        }

        feed.count = initialCount
        for step in 0 ..< 3 {
            if step > 0 {
                feed.command = .top
                try await waitForPhase("return to top before reveal \(step)") { firstRowIsVisible() }
                feed.count += 1
            }
            feed.revision = step + 1
            // Wait for a visible row measured at the new count and revision before issuing the command.
            try await waitForPhase("mount current rows before reveal \(step)") { firstRowIsVisible() }
            try await checkBottom(step: step)
        }

        XCTAssertFalse(pane.window.isVisible)
        guard checkDetached else { return }
        let correctionsAtBottom = feed.corrections
        let bottom = try XCTUnwrap(pane.scrollPosition)
        let framesAtBottom = feed.frames
        let clip = bottom.scroll.contentView
        let direction: CGFloat = clip.isFlipped ? -1 : 1
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: clip.bounds.minY + 700 * direction))
        bottom.scroll.reflectScrolledClipView(clip)
        // The native clip can move before SwiftUI publishes new row frames. The
        // row count and revision alone do not distinguish the old viewport.
        var lastAnchor: (key: Int, frame: CGRect, clipY: CGFloat)?
        var stablePasses = 0
        try await waitForPhase("settle a native scroll away from bottom") {
            let frames = feed.frames
            guard let position = pane.scrollPosition, position.bottomGap > 32,
                  abs(position.visible.minY - bottom.visible.minY) > 32,
                  let row = frames.filter({ $0.value.intersects(viewport) }).min(by: { $0.value.minY < $1.value.minY }),
                  framesAtBottom[row.key] != row.value
            else {
                lastAnchor = nil
                stablePasses = 0
                return false
            }
            let stable = lastAnchor.map {
                $0.key == row.key && abs($0.frame.minY - row.value.minY) < 0.5 && abs($0.clipY - position.visible.minY) < 1
            } ?? false
            stablePasses = stable ? stablePasses + 1 : 0
            lastAnchor = (row.key, row.value, position.visible.minY)
            return stablePasses == 3
        }
        let anchor = try XCTUnwrap(lastAnchor)
        for i in 0 ..< 8 {
            feed.revision += 1
            if i.isMultiple(of: 2) { feed.count += 1 }
            var previousAnchor: (row: CGFloat, clip: CGFloat, bottomGap: CGFloat)?
            var stableAnchorPasses = 0
            try await waitForPhase("settle detached row \(anchor.key) after update \(i)") {
                guard let frame = feed.frames[anchor.key], let position = pane.scrollPosition else {
                    previousAnchor = nil
                    stableAnchorPasses = 0
                    return false
                }
                let sample = (row: frame.minY, clip: position.visible.minY, bottomGap: position.bottomGap)
                let stable = previousAnchor.map {
                    abs($0.row - sample.row) < 0.5 && abs($0.clip - sample.clip) < 0.5
                        && abs($0.bottomGap - sample.bottomGap) < 0.5
                } ?? false
                stableAnchorPasses = stable ? stableAnchorPasses + 1 : 1
                previousAnchor = sample
                return stableAnchorPasses == 3
            }
            let current = try XCTUnwrap(feed.frames[anchor.key])
            XCTAssertEqual(current.minY, anchor.frame.minY, accuracy: 1)
            XCTAssertGreaterThan(try XCTUnwrap(pane.scrollPosition).bottomGap, 32)
        }
        XCTAssertEqual(feed.completed, 3)
        XCTAssertEqual(feed.settled, 3)
        XCTAssertEqual(feed.corrections, correctionsAtBottom)
        // A reader can jump back to the end after the detached updates.
        // This explicit command uses the ordinary path, without a restore token.
        feed.isRestoring = false
        try await checkBottom(step: 3)
        XCTAssertFalse(pane.window.isVisible)
    }

    private struct ScrollPosition {
        let scroll: NSScrollView
        let visible: CGRect
        let bounds: CGRect
        let flipped: Bool

        var topGap: CGFloat {
            flipped ? visible.minY - bounds.minY : bounds.maxY - visible.maxY
        }

        var bottomGap: CGFloat {
            flipped ? bounds.maxY - visible.maxY : visible.minY - bounds.minY
        }
    }

    @MainActor
    private final class MountedPane {
        let feed: Feed
        let host: NSHostingView<Pane>
        let window: NSWindow

        init(feed: Feed) {
            self.feed = feed
            host = NSHostingView(rootView: Pane(feed: feed))
            window = NSWindow(contentRect: CGRect(origin: .zero, size: viewport), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            feed.mountedPane = self
        }

        var scrollPosition: ScrollPosition? {
            guard let scroll = AgentTranscriptBottomRevealTests.scrollView(in: host),
                  scroll.window === window, let document = scroll.documentView else { return nil }
            return ScrollPosition(scroll: scroll, visible: scroll.documentVisibleRect, bounds: document.bounds, flipped: document.isFlipped)
        }

        func close() {
            feed.cancelReveal()
            feed.heldWitness = nil
            feed.heldDeadline = nil
            window.contentView = nil
            window.close()
        }
    }

    private struct HostedLayoutTimeout: Error, CustomStringConvertible {
        let description: String
    }

    private func waitForLayout(
        _ panes: [MountedPane], details: () -> String = { "" }, until ready: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            panes.forEach { $0.host.layoutSubtreeIfNeeded() }
            if ready() { return }
            guard ContinuousClock.now < deadline else { break }
            try await Task.sleep(for: .milliseconds(12))
        }
        throw HostedLayoutTimeout(description: "Hosted transcript did not reach the expected layout or request state. \(details())")
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    private enum Command: Equatable {
        case idle
        case top
        case bottom(UUID)
    }

    @MainActor
    private final class Feed: ObservableObject {
        let restoredEntries: [AgentTranscriptRenderEntries.Entry]

        init(restoredEntries: [AgentTranscriptRenderEntries.Entry]) {
            self.restoredEntries = restoredEntries
        }

        func mountedID(at index: Int) -> AnyHashable {
            guard restoredEntries.indices.contains(index) else { return AnyHashable(index) }
            let entry = restoredEntries[index]
            return entry.isFirstInBlock ? AnyHashable(entry.block.id) : AnyHashable(entry.id)
        }

        func label(at index: Int) -> String {
            guard restoredEntries.indices.contains(index) else { return String(index) }
            let entry = restoredEntries[index]
            return entry.item?.text ?? entry.block.id
        }

        @Published var count = 0
        @Published var revision = 0
        @Published var command = Command.idle
        @Published var mount = 0
        @Published var pending: Reveal?
        var requestID: UUID? {
            pending?.witnessID
        }

        let gate = ProgrammaticScrollGate()
        var admittedBottomCommandID: UUID?
        var finish: (() -> Void)?
        var holdWitness = false
        var heldWitness: (() -> Void)?
        var holdDeadline = false
        var heldDeadline: (() -> Void)?
        var firstHeldState: (inFlight: Bool, completed: Int)?
        var deadlineFinish: ContinuousClock.Instant?
        weak var mountedPane: MountedPane?
        var isRestoring = false
        var revealLayout = Reveal.RevealLayout()
        var placements: [String] = []
        var completed = 0
        var settled = 0
        var corrections: [UUID] = []
        var correctionsCompleted = 0
        var correctionsSettled = 0
        private let tabID = UUID()
        private var restoreState = RehydrateRestoreState()

        func scheduleReveal(commandID: UUID, corrective: Bool = false) {
            let attemptID = corrective ? UUID() : commandID
            let scope = mount
            let key = AgentTranscriptRehydrateRetryKey(tabID: tabID, presentationRevision: revision, layoutPassToken: UInt64(scope))
            let intent = AgentTranscriptScrollIntent.bottom(animated: false, reason: .sessionSwitchRestore)
            revealLayout = .init()
            gate.schedule(after: 0, settleAfter: isRestoring ? intent.settleDelay : 0, onSettled: { [weak self] in
                guard let self, command == .bottom(commandID), mount == scope, revision == key.presentationRevision else { return }
                if corrective { correctionsSettled += 1 } else { settled += 1 }
                // The app measures again after the gate settles. The final row can
                // first become visible as the deadline move takes effect.
                guard isRestoring, let gap = mountedPane?.scrollPosition?.bottomGap,
                      gap > AgentModeChatDetailView.scrollButtonVisibilityThreshold,
                      restoreState.claimSettledBottomRetry(for: key, isStreaming: false) else { return }
                corrections.append(commandID)
                scheduleReveal(commandID: commandID, corrective: true)
            }, deferredAction: { [weak self] finish in
                guard let self else { return }
                self.finish = finish
                pending = Reveal(
                    id: attemptID, scope: scope, entryID: count - 1,
                    revisionFence: .init(revision: key.presentationRevision, allowsRevisionMismatch: true)
                )
            })
        }

        func cancelReveal() {
            gate.cancel()
            finish = nil
            pending = nil
        }

        var observedFrames: [Int: ObservedFrame] = [:]
        var frames: [Int: CGRect] {
            observedFrames.compactMapValues { observation in
                observation.count == count && observation.revision == revision ? observation.frame : nil
            }
        }

        var visibleFrameCount: Int {
            frames.values.count(where: { $0.intersects(CGRect(origin: .zero, size: AgentTranscriptBottomRevealTests.viewport)) })
        }
    }

    private struct ObservedFrame: Equatable {
        let count: Int
        let revision: Int
        let frame: CGRect
    }

    private enum FramesKey: PreferenceKey {
        static var defaultValue: [Int: ObservedFrame] {
            [:]
        }

        static func reduce(value: inout [Int: ObservedFrame], nextValue: () -> [Int: ObservedFrame]) {
            value.merge(nextValue(), uniquingKeysWith: { _, last in last })
        }
    }

    private struct Pane: View {
        @ObservedObject var feed: Feed

        var body: some View {
            let count = feed.count
            let revision = feed.revision
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            Color.clear.frame(height: 1).id("top")
                            ForEach(0 ..< count, id: \.self) { index in
                                let tailHeight = index >= count - 3 ? revision * 31 : 0
                                Text(feed.label(at: index))
                                    .frame(height: CGFloat(32 + ((index * 37 + tailHeight) % 170)))
                                    .background {
                                        GeometryReader { geometry in
                                            let frame = geometry.frame(in: .named(TranscriptBottomRevealFrameKey.coordinateSpace))
                                            let observation = ObservedFrame(count: count, revision: revision, frame: frame)
                                            Color.clear.preference(key: FramesKey.self, value: [index: observation])
                                        }
                                    }
                                    .modifier(TranscriptBottomRevealWitness(
                                        requestID: index == count - 1 ? feed.requestID : nil,
                                        presentationRevision: index == count - 1 ? revision : 0
                                    ))
                                    .id(feed.mountedID(at: index))
                            }
                        }
                        VStack(spacing: 12) {
                            Text("Running")
                            Color.clear.frame(height: 1).id(SwiftUITranscriptScrollDriver.bottomTargetID)
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, minHeight: AgentTranscriptBottomRevealTests.viewport.height, alignment: .topLeading)
                }
                .hostedRestoreAnchor(feed.isRestoring && feed.pending != nil)
                .id(feed.mount)
                .coordinateSpace(name: TranscriptBottomRevealFrameKey.coordinateSpace)
                .onChange(of: feed.mount) { _, _ in feed.cancelReveal() }
                .onPreferenceChange(FramesKey.self) { feed.observedFrames = $0 }
                .onPreferenceChange(TranscriptBottomRevealFrameKey.self) { frame in
                    guard let frame, frame.requestID == feed.requestID, frame.isVisible(in: AgentTranscriptBottomRevealTests.viewport) else { return }
                    let complete = { apply(.row(frame, viewport: AgentTranscriptBottomRevealTests.viewport), proxy: proxy) }
                    if feed.holdWitness {
                        if feed.heldWitness == nil {
                            feed.firstHeldState = (feed.gate.isInFlight, feed.completed)
                            feed.heldWitness = complete
                        }
                    } else {
                        complete()
                    }
                }
                .task(id: feed.pending?.witnessID) { [id = feed.pending?.witnessID] in
                    guard let id else { return }
                    do { try await Task.sleep(for: Reveal.revealDelay) } catch { return }
                    apply(.reveal(id), proxy: proxy)
                }
                .task(id: feed.pending?.id) { [id = feed.pending?.id] in
                    guard let id else { return }
                    // Only interruption tests control the order of callbacks.
                    // The landing and deadline tests run the production timer.
                    if feed.holdDeadline {
                        feed.heldDeadline = { apply(.deadline(id), proxy: proxy) }
                        return
                    }
                    do { try await Task.sleep(for: Reveal.deadline) } catch { return }
                    apply(.deadline(id), proxy: proxy)
                }
                .onChange(of: feed.command) { _, command in
                    guard feed.command == command else { return }
                    switch command {
                    case .idle: feed.cancelReveal()
                    case .top:
                        feed.cancelReveal()
                        proxy.scrollTo("top", anchor: .top)
                    case let .bottom(id):
                        // A published command can remain visible after the request settles.
                        guard feed.admittedBottomCommandID != id else { return }
                        feed.admittedBottomCommandID = id
                        feed.cancelReveal()
                        feed.deadlineFinish = nil
                        feed.placements.removeAll()
                        feed.scheduleReveal(commandID: id)
                    }
                }
            }
            .frame(width: AgentTranscriptBottomRevealTests.viewport.width, height: AgentTranscriptBottomRevealTests.viewport.height)
        }

        private func apply(_ event: Reveal.Event, proxy: ScrollViewProxy) {
            guard let pending = feed.pending else { return }
            let driver = SwiftUITranscriptScrollDriver(proxy: proxy)
            var action = pending.action(
                for: event, scope: feed.mount, entryID: feed.count - 1,
                revision: feed.revision, canScroll: feed.gate.isInFlight
            )
            if feed.isRestoring {
                action = feed.revealLayout.resolve(action, for: event, revision: feed.revision)
            }
            switch action {
            case .ignore: break
            case .cancel: feed.cancelReveal()
            case .reveal:
                feed.revealLayout.willMoveToRow(witnessID: pending.witnessID)
                driver.revealBottomEntry(id: feed.mountedID(at: pending.entryID))
            case .finish:
                guard let finish = feed.finish else { return }
                let gap = feed.mountedPane?.scrollPosition?.bottomGap
                let atBottom = gap.map { $0 <= AgentModeChatDetailView.scrollButtonVisibilityThreshold } ?? false
                let landing = feed.revealLayout.landing(
                    for: event, witnessID: pending.witnessID, measuredAtBottom: atBottom, restoring: feed.isRestoring
                )
                if landing != .wait {
                    feed.placements.append("\(landing) on \(event) at \(String(describing: gap))")
                }
                switch landing {
                case .wait: return
                case .place:
                    driver.scrollToBottom(animated: false)
                    return
                case .finish, .finishInPlace, .correct: break
                }
                if case .deadline = event { feed.deadlineFinish = .now }
                feed.finish = nil
                feed.pending = nil
                if landing == .finish || landing == .correct { driver.scrollToBottom(animated: false) }
                if pending.id == feed.admittedBottomCommandID {
                    feed.completed += 1
                } else {
                    feed.correctionsCompleted += 1
                }
                finish()
            }
        }
    }
}

@MainActor
final class AgentTranscriptRenderEntriesTests: XCTestCase {
    func testUnchangedBlockStorageReusesEntriesButRecentAssistantMembershipRebuildsChunks() {
        let text = String(repeating: "A full paragraph in a finalized reply.\n\n", count: 500)
        let item = AgentChatItem.assistant(text, sequenceIndex: 1)
        let blocks = [AgentTranscriptRenderBlock(
            id: "reply", kind: .conclusion, turnID: UUID(), retentionTier: .full,
            rows: [item], isArchived: false
        )]
        let initial = AgentTranscriptRenderEntries(blocks: blocks)
        XCTAssertEqual(initial.entries.count, 1)
        let same = AgentTranscriptRenderEntries(blocks: blocks, reusing: initial)
        initial.entries.withUnsafeBufferPointer { old in
            same.entries.withUnsafeBufferPointer { new in
                XCTAssertEqual(old.baseAddress, new.baseAddress)
            }
        }
        let recent = AgentTranscriptRenderEntries(blocks: blocks, recentAssistantItemIDs: [item.id], reusing: same)
        let chunks = recent.entries.compactMap(\.assistantChunk)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.map(\.slice.text).joined(), text)
        let settled = AgentTranscriptRenderEntries(blocks: blocks, reusing: recent)
        XCTAssertEqual(settled.entries.map(\.id), initial.entries.map(\.id))
    }

    func testLongAssistantMessagePromotesToChunkLeavesAndReusesPrefixIncrementally() {
        let turn1ID = UUID()
        let turn2ID = UUID()
        let user1 = AgentChatItem.user("First turn", sequenceIndex: 1)
        let editResult = AgentChatItem.toolResult(
            name: "apply_edits",
            resultJSON: "{\"status\":\"ok\"}",
            isError: false,
            sequenceIndex: 2
        )
        let block1 = AgentTranscriptRenderBlock(
            id: "turn-\(turn1ID.uuidString)",
            kind: .standaloneTool,
            turnID: turn1ID,
            retentionTier: .full,
            rows: [user1, editResult],
            isArchived: false
        )

        let paragraph = String(repeating: "Streaming assistant response paragraph line.\n", count: 8) + "\n"
        let assistantID = UUID()
        let initialText = String(repeating: paragraph, count: 40)
        let assistant1 = AgentChatItem(
            id: assistantID,
            kind: .assistant,
            text: initialText,
            sequenceIndex: 3,
            isStreaming: true
        )
        let block2Initial = AgentTranscriptRenderBlock(
            id: "turn-\(turn2ID.uuidString)",
            kind: .conclusion,
            turnID: turn2ID,
            retentionTier: .full,
            rows: [assistant1],
            isArchived: false
        )

        let first = AgentTranscriptRenderEntries(blocks: [block1, block2Initial])
        let firstChunks = first.entries.compactMap(\.assistantChunk)
        XCTAssertGreaterThan(firstChunks.count, 1)
        XCTAssertTrue(firstChunks.first?.isFirstChunk == true)
        XCTAssertTrue(firstChunks.last?.isLastChunk == true)
        XCTAssertEqual(firstChunks.map(\.slice.text).joined(), initialText)
        XCTAssertEqual(first.defaultRenderMetadata.mostRecentEditItemID, editResult.id)

        let extendedText = initialText + String(repeating: paragraph, count: 12)
        let assistant2 = AgentChatItem(
            id: assistantID,
            kind: .assistant,
            text: extendedText,
            sequenceIndex: 3,
            isStreaming: true
        )
        let block2Extended = AgentTranscriptRenderBlock(
            id: "turn-\(turn2ID.uuidString)",
            kind: .conclusion,
            turnID: turn2ID,
            retentionTier: .full,
            rows: [assistant2],
            isArchived: false
        )

        let incremental = AgentTranscriptRenderEntries(
            blocks: [block1, block2Extended],
            reusing: first
        )
        let full = AgentTranscriptRenderEntries(blocks: [block1, block2Extended])

        XCTAssertEqual(incremental.entries.map(\.id), full.entries.map(\.id))
        XCTAssertEqual(incremental.defaultRenderMetadata, full.defaultRenderMetadata)
        XCTAssertEqual(incremental.defaultRenderMetadata.mostRecentEditItemID, editResult.id)

        let frozenCount = firstChunks.count - 1
        let incrementalChunks = incremental.entries.compactMap(\.assistantChunk)
        XCTAssertEqual(
            Array(incrementalChunks.prefix(frozenCount).map(\.slice.startUTF8)),
            Array(firstChunks.prefix(frozenCount).map(\.slice.startUTF8))
        )
        XCTAssertEqual(incrementalChunks.map(\.slice.text).joined(), extendedText)

        // Mutating an earlier block's row text while preserving block ID & row count must not reuse stale prefix entries.
        var editedUser = user1
        editedUser.text = "Edited first turn"
        let block1Edited = AgentTranscriptRenderBlock(
            id: block1.id,
            kind: block1.kind,
            turnID: block1.turnID,
            retentionTier: block1.retentionTier,
            rows: [editedUser, editResult],
            isArchived: false
        )
        let afterEarlierEdit = AgentTranscriptRenderEntries(
            blocks: [block1Edited, block2Extended],
            reusing: incremental
        )
        XCTAssertEqual(afterEarlierEdit.entries.first?.item?.text, "Edited first turn")

        func collapsedRange(hiddenTurnCount: Int) -> AgentTranscriptRenderBlock {
            AgentTranscriptRenderBlock(
                id: "collapsed-range",
                kind: .collapsedHistoryRange,
                turnID: block1.turnID,
                retentionTier: .full,
                rows: [],
                isArchived: false,
                collapsedHistoryRange: .init(hiddenTurnCount: hiddenTurnCount),
                defaultPresentation: .collapsed
            )
        }

        let previousWindow = AgentTranscriptRenderEntries(blocks: [collapsedRange(hiddenTurnCount: 5), block2Extended])
        let updatedWindow = AgentTranscriptRenderEntries(
            blocks: [collapsedRange(hiddenTurnCount: 6), block2Extended],
            reusing: previousWindow
        )
        XCTAssertEqual(updatedWindow.entries.first?.block.collapsedHistoryRange?.hiddenTurnCount, 6)
    }

    func testStreamRuntimeUsesBackgroundFlushDelayForUnpresentedSessionAndFlushesImmediatelyOnDemand() async throws {
        let viewModel = AgentModeViewModel(
            testWorkspacePath: NSTemporaryDirectory(),
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) }
        )
        let tabID = UUID()
        viewModel.test_setCurrentTabIDOverride(UUID())
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.runState = .running

        let stream = viewModel.streamRuntime
        let backgroundDelayStarted = expectation(description: "Background assistant flush delay started")
        let backgroundDelayGate = AsyncStream<Void>.makeStream()
        var presentedDelayCalls = 0
        var backgroundDelayCalls = 0
        stream.assistantFlushDelay = {
            presentedDelayCalls += 1
        }
        stream.backgroundAssistantFlushDelay = {
            backgroundDelayCalls += 1
            backgroundDelayStarted.fulfill()
            var iterator = backgroundDelayGate.stream.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
        }

        stream.enqueueAssistantDelta("background chunk ", session: session)
        let backgroundTask = try XCTUnwrap(session.assistantDeltaFlushTask)
        await fulfillment(of: [backgroundDelayStarted], timeout: 3)
        XCTAssertEqual(backgroundDelayCalls, 1)
        XCTAssertEqual(presentedDelayCalls, 0)
        XCTAssertEqual(session.pendingAssistantDelta, "background chunk ")

        // Switching presentation to this session flushes pending delta immediately.
        viewModel.test_setCurrentTabIDOverride(tabID)
        XCTAssertTrue(viewModel.canBuildOrPublishActiveTranscriptBindings(for: session))
        viewModel.applySessionToBindings(session)
        XCTAssertTrue(session.pendingAssistantDelta.isEmpty)
        XCTAssertEqual(session.items.last?.text, "background chunk ")
        XCTAssertTrue(backgroundTask.isCancelled)
        backgroundDelayGate.continuation.finish()
        await backgroundTask.value

        stream.enqueueAssistantDelta("foreground chunk", session: session)
        let presentedTask = try XCTUnwrap(session.assistantDeltaFlushTask)
        await presentedTask.value
        XCTAssertEqual(presentedDelayCalls, 1)
        XCTAssertEqual(session.items.last?.text, "background chunk foreground chunk")
    }

    private func replyBlock(_ id: String, text: String = "reply") -> AgentTranscriptRenderBlock {
        .init(
            id: id, kind: .standaloneAssistant, turnID: UUID(), retentionTier: .full,
            rows: [.assistant(text, sequenceIndex: 1)], isArchived: false
        )
    }

    func testLegacyScrollObserverResetsResponseOnlyForItsOwningViewport() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NSScrollView()
        let probe = LegacyTranscriptScrollObserver.Probe(frame: .zero)
        var state = HistoryPrependAnchorState()
        state.navigationResponseID = "reply"
        probe.userMoved = { state.userMoved() }
        scroll.documentView = probe
        window.contentView = scroll
        let name = NSScrollView.willStartLiveScrollNotification
        NotificationCenter.default.post(name: name, object: NSScrollView())
        XCTAssertEqual(state.navigationResponseID, "reply")
        NotificationCenter.default.post(name: name, object: scroll)
        XCTAssertNil(state.navigationResponseID)
        scroll.documentView = nil
        state.navigationResponseID = "another reply"
        NotificationCenter.default.post(name: name, object: scroll)
        XCTAssertEqual(state.navigationResponseID, "another reply")
    }

    func testResponseNavigationFollowsBlockIdentityAcrossPrependAndResetsOnScroll() {
        let tab = UUID()
        let first = replyBlock("first"), last = replyBlock("last")
        var state = HistoryPrependAnchorState()
        state.navigationTabID = tab
        state.navigationResponseID = first.id
        func index(_ entries: AgentTranscriptRenderEntries, for tabID: UUID) -> Int {
            AgentTranscriptHistoryNavigationPolicy.resolvedNavigationResponseIndex(
                navigation: entries.navigation, state: state, currentTabID: tabID,
                isNearBottom: true, isPinnedToLiveBottom: false, visibleMinY: 900
            )
        }
        let initial = AgentTranscriptRenderEntries(blocks: [first, last])
        XCTAssertEqual(index(initial, for: tab), 0)
        let older = replyBlock("older")
        let extended = AgentTranscriptRenderEntries(blocks: [older, first, last], reusing: initial)
        XCTAssertEqual(index(extended, for: tab), 1)
        XCTAssertEqual(index(extended, for: UUID()), 2)
        state.userMoved()
        XCTAssertEqual(index(extended, for: tab), 2)
        let replacement = AgentTranscriptRenderEntries(blocks: [older, first, replyBlock("new")], reusing: extended)
        XCTAssertEqual(replacement.navigation.responseIDs, ["older", "first", "new"])
        XCTAssertFalse(replacement.navigation.hasExpandableTools)
    }

    func testPrependIgnoresTailGrowthAndConsumesOnlyOneMatchingCorrection() throws {
        let tab = UUID()
        let anchor = replyBlock("anchor"), older = replyBlock("older")
        let metrics = AgentTranscriptScrollMetrics(visibleMinY: 20, contentHeight: 800, viewportHeight: 300)
        let changed = AgentTranscriptScrollMetrics(visibleMinY: 20, contentHeight: 1040, viewportHeight: 300)
        var state = HistoryPrependAnchorState()
        let pending = try XCTUnwrap(AgentTranscriptHistoryNavigationPolicy.makePendingPrependAnchor(
            tabID: tab, blocks: [anchor], metrics: metrics, revealsArchivedHistory: true
        ))
        typealias Correction = AgentTranscriptHistoryNavigationPolicy.PrependCorrection
        func settle(
            _ blocks: [AgentTranscriptRenderBlock], loaded: Bool = true, supportsOffsets: Bool = true
        ) -> Correction? {
            AgentTranscriptHistoryNavigationPolicy.settlePendingPrepend(
                state: &state, currentTabID: tab, metrics: changed,
                presentation: .init(tabID: tab, visibleBlocks: blocks, isCompressedHistoryRevealed: loaded),
                supportsOffsets: supportsOffsets
            )
        }

        state.pendingAnchor = pending
        XCTAssertNil(settle([anchor, replyBlock("tail")], loaded: false))
        XCTAssertEqual(settle([older, anchor]), .offset(260))
        XCTAssertNil(settle([older, anchor]))

        state.pendingAnchor = pending
        XCTAssertEqual(settle([older, anchor], supportsOffsets: false), .anchor("anchor"))
        state.pendingAnchor = AgentTranscriptHistoryNavigationPolicy.makePendingPrependAnchor(
            tabID: tab, blocks: [anchor], metrics: metrics, revealsArchivedHistory: true, expandsExistingRows: true
        )
        XCTAssertEqual(settle([older, anchor]), .anchor("anchor"))
        XCTAssertNil(state.pendingAnchor)
        state.pendingAnchor = pending
        XCTAssertEqual(settle([older, anchor, replyBlock("tail")]), .anchor("anchor"))
        state.pendingAnchor = pending
        XCTAssertNil(settle([anchor, replyBlock("tail")]))
        XCTAssertNil(state.pendingAnchor)
        state.pendingAnchor = pending
        state.userMoved()
        XCTAssertNil(settle([older, anchor]))
    }

    func testTranscriptUIStoreReusesRenderEntriesWhenOnlyAuxiliaryStateChanges() throws {
        let store = AgentTranscriptUIStore()
        let tabID = UUID()
        let assistantItem = AgentChatItem.assistant("Streaming response content", sequenceIndex: 1)
        let block = AgentTranscriptRenderBlock(
            id: "block:\(assistantItem.id.uuidString)",
            kind: .standaloneAssistant,
            turnID: UUID(),
            retentionTier: .full,
            rows: [assistantItem],
            isArchived: false,
            primaryAnchor: nil,
            anchorActivityID: assistantItem.id,
            activityIDs: [assistantItem.id]
        )
        let presentation = AgentTranscriptPresentationSnapshot(
            tabID: tabID,
            revision: 1,
            visibleBlocks: [block],
            workingBlocks: [block],
            visibleRows: [assistantItem],
            workingRows: [assistantItem],
            metadata: .init(recentAssistantItemIDs: [assistantItem.id])
        )
        var snapshot = AgentTranscriptUISnapshot.empty
        snapshot.currentTabID = tabID
        snapshot.presentation = presentation
        snapshot.presentationRevision = 1
        snapshot.panePresentation = .transcript

        store.update(snapshot)
        let initialEntries = try XCTUnwrap(store.snapshot.renderEntries)
        XCTAssertTrue(initialEntries.matches(blocks: [block], recentAssistantItemIDs: [assistantItem.id]))

        var auxiliaryUpdate = snapshot
        auxiliaryUpdate.runtimeFooterByItemID = [
            assistantItem.id: AgentMessageRuntimeFooter(
                itemID: assistantItem.id,
                anchorDate: Date(),
                completedDate: Date(),
                statusText: "Done"
            )
        ]
        auxiliaryUpdate.renderEntries = nil
        store.update(auxiliaryUpdate)
        let reused = try XCTUnwrap(store.snapshot.renderEntries)
        XCTAssertFalse(initialEntries.entries.isEmpty)
        initialEntries.entries.withUnsafeBufferPointer { before in
            reused.entries.withUnsafeBufferPointer { after in
                XCTAssertEqual(before.baseAddress, after.baseAddress)
            }
        }
        XCTAssertFalse(initialEntries.matches(blocks: [block], recentAssistantItemIDs: []))
        var updated = assistantItem
        updated.text = "changed"
        let updatedBlock = AgentTranscriptRenderBlock(
            id: block.id, kind: block.kind, turnID: block.turnID, retentionTier: .full, rows: [updated],
            isArchived: false, anchorActivityID: updated.id, activityIDs: block.activityIDs
        )
        auxiliaryUpdate.presentationRevision += 1
        auxiliaryUpdate.presentation = .init(
            tabID: tabID, revision: 2, visibleBlocks: [updatedBlock], workingBlocks: [updatedBlock],
            visibleRows: [updated], workingRows: [updated], metadata: presentation.metadata
        )
        store.update(auxiliaryUpdate)
        XCTAssertEqual(store.snapshot.renderEntries?.entries.first?.block.rows.first?.text, "changed")
    }

    private func tabSnapshot(
        _ tabID: UUID, item: AgentChatItem, owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner
    ) -> AgentTranscriptUISnapshot {
        let block = AgentTranscriptRenderBlock(
            id: "block:\(item.id.uuidString)",
            kind: .standaloneAssistant,
            turnID: UUID(),
            retentionTier: .full,
            rows: [item],
            isArchived: false,
            primaryAnchor: nil,
            anchorActivityID: item.id,
            activityIDs: [item.id]
        )
        var snapshot = AgentTranscriptUISnapshot.empty
        snapshot.currentTabID = tabID
        snapshot.presentation = AgentTranscriptPresentationSnapshot(
            tabID: tabID,
            revision: 1,
            visibleBlocks: [block],
            workingBlocks: [block],
            visibleRows: [item],
            workingRows: [item],
            metadata: .init(recentAssistantItemIDs: [item.id])
        )
        snapshot.presentationRevision = 1
        snapshot.panePresentation = .transcript
        snapshot.paneTarget = .init(
            owner: .owner(owner), tabID: tabID, sessionActivationGeneration: 1,
            scope: .init(
                owner: owner, tabID: tabID, sessionIdentity: nil,
                binding: .init(tabID: tabID, sessionID: UUID(), generation: UUID()),
                bindingTransitionGeneration: 1
            )
        )
        return snapshot
    }

    func testTranscriptUIStoreReusesCachedRenderEntriesAcrossTabSwitches() throws {
        let store = AgentTranscriptUIStore()
        let owner = AgentWorkspaceSessionIndexStore.SessionIndexOwner(workspaceID: UUID(), activationEpoch: 1)
        let tab = UUID()
        var first = tabSnapshot(tab, item: .assistant("First", sequenceIndex: 1), owner: owner)
        let second = tabSnapshot(UUID(), item: .assistant("Second", sequenceIndex: 1), owner: owner)
        store.update(first)
        let original = try XCTUnwrap(store.snapshot.renderEntries)
        store.update(second)
        XCTAssertEqual(store.snapshot.renderEntries?.entries.first?.item?.text, "Second")

        first.paneTarget = .init(owner: .owner(owner), tabID: tab, sessionActivationGeneration: 3, scope: first.paneTarget.scope)
        store.update(first)
        let restored = try XCTUnwrap(store.snapshot.renderEntries)
        original.entries.withUnsafeBufferPointer { before in
            restored.entries.withUnsafeBufferPointer { after in
                XCTAssertEqual(before.baseAddress, after.baseAddress)
            }
        }
    }

    func testColdTabEvictionReleasesRowsAndRenderEntriesButProtectsReadersAndRebinds() throws {
        let viewModel = AgentModeViewModel(
            testWorkspacePath: NSTemporaryDirectory(),
            codexControllerFactory: { _, _, _, _, _, _ in LifecycleNoopCodexController(recorder: LifecycleRecorder()) }
        )
        let scope = viewModel.runtimeSessionStore
        let tabs = (0 ..< 8).map { _ in scope.makeSession(tabID: UUID()) }
        scope.replaceSessions(Dictionary(uniqueKeysWithValues: tabs.map { ($0.tabID, $0) }))
        let peer = scope.presentation.observeTranscriptChanges(for: tabs[0]) {}
        defer { peer.cancel() }
        func present(_ index: Int) {
            let tab = tabs[index]
            viewModel.test_setCurrentTabIDOverride(tab.tabID)
            if tab.items.isEmpty {
                tab.setItemsSilently([.user("Question", sequenceIndex: 0), .assistant("Answer", sequenceIndex: 1)], reason: .persistedSessionHydration)
                AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: tab)
            }
            viewModel.evictInactiveDisplayProjections(retainingActiveTabID: tab.tabID)
            XCTAssertFalse(tab.workingTranscriptProjection.workingBlocks.isEmpty)
        }

        present(0)
        present(1)
        tabs[1].beginPersistentBindingTransition()
        present(2)
        // Hydration can install real blocks while invalidating their reuse proof.
        tabs[2].displayProjectionSyncState = nil
        let store = viewModel.ui.transcript
        let owner = AgentWorkspaceSessionIndexStore.SessionIndexOwner(workspaceID: UUID(), activationEpoch: 1)
        let old = tabSnapshot(tabs[2].tabID, item: .assistant("Old", sequenceIndex: 1), owner: owner)
        store.update(old)
        let original = try XCTUnwrap(store.snapshot.renderEntries)
        store.update(tabSnapshot(tabs[3].tabID, item: .assistant("Visible", sequenceIndex: 1), owner: owner))
        for index in 3 ... 6 {
            present(index)
        }
        XCTAssertFalse(tabs[0].workingTranscriptProjection.workingBlocks.isEmpty)
        XCTAssertFalse(tabs[1].workingTranscriptProjection.workingBlocks.isEmpty)
        XCTAssertTrue(tabs[2].workingTranscriptProjection.workingBlocks.isEmpty)
        XCTAssertFalse(tabs[2].transcript.turns.isEmpty)
        for index in 3 ... 6 {
            XCTAssertFalse(tabs[index].workingTranscriptProjection.workingBlocks.isEmpty)
        }

        peer.cancel()
        present(3)
        present(7)
        XCTAssertTrue(tabs[0].workingTranscriptProjection.workingBlocks.isEmpty)
        XCTAssertTrue(tabs[4].workingTranscriptProjection.workingBlocks.isEmpty)
        XCTAssertFalse(tabs[3].workingTranscriptProjection.workingBlocks.isEmpty)

        // No additional populated snapshots were presented. The runtime eviction must
        // still have retired this render entry before the store reached its own limit.
        store.update(old)
        let returned = try XCTUnwrap(store.snapshot.renderEntries)
        original.entries.withUnsafeBufferPointer { before in
            returned.entries.withUnsafeBufferPointer { after in
                XCTAssertNotEqual(before.baseAddress, after.baseAddress)
            }
        }
    }

    func testRenderEntryCacheCannotCrossASavedSessionRebind() throws {
        let store = AgentTranscriptUIStore()
        let owner = AgentWorkspaceSessionIndexStore.SessionIndexOwner(workspaceID: UUID(), activationEpoch: 1)
        let tab = UUID()
        var first = tabSnapshot(tab, item: .assistant("Original", sequenceIndex: 1), owner: owner)
        let sessionID = try XCTUnwrap(first.paneTarget.scope?.binding?.sessionID)
        store.update(first)
        let original = try XCTUnwrap(store.snapshot.renderEntries)
        store.update(tabSnapshot(UUID(), item: .assistant("Another tab", sequenceIndex: 1), owner: owner))

        // Keep even the backing blocks identical. Only the saved binding has changed.
        first.paneTarget = .init(
            owner: .owner(owner), tabID: tab, sessionActivationGeneration: 3,
            scope: .init(
                owner: owner, tabID: tab, sessionIdentity: nil,
                binding: .init(tabID: tab, sessionID: sessionID, generation: UUID()),
                bindingTransitionGeneration: 2
            )
        )
        store.update(first)
        let rebound = try XCTUnwrap(store.snapshot.renderEntries)
        XCTAssertEqual(rebound.entries.first?.item?.text, "Original")
        original.entries.withUnsafeBufferPointer { before in
            rebound.entries.withUnsafeBufferPointer { after in
                XCTAssertNotEqual(before.baseAddress, after.baseAddress)
            }
        }
    }

    func testBulkToolDisclosureOverridesAndAllowsIndividualToggle() {
        let store = AgentTranscriptDisclosureStore()
        let workspaceID = UUID()
        let tabA = UUID()
        let tabB = UUID()
        let itemID = UUID()
        let keyA = AgentTranscriptDisclosureStore.Key(
            workspaceID: workspaceID, tabID: tabA, itemID: itemID, control: "BashResultCard", isTool: true
        )
        let keyB = AgentTranscriptDisclosureStore.Key(
            workspaceID: workspaceID, tabID: tabB, itemID: itemID, control: "BashResultCard", isTool: true
        )

        store.setDisclosureChoice(true, for: keyA)
        store.setDisclosureChoice(true, for: keyB)
        store.setBlockDisclosureChoice(true, workspaceID: workspaceID, tabID: tabA, blockID: "cluster:1")

        let initialRevision = store.revision
        store.setAllToolDisclosures(expanded: false, workspaceID: workspaceID, tabID: tabA)

        XCTAssertEqual(store.revision, initialRevision + 1)
        XCTAssertEqual(store.activeBulkToolFoldTarget(for: tabA, workspaceID: workspaceID), false)
        XCTAssertEqual(store.blockDisclosureChoice(workspaceID: workspaceID, tabID: tabA, blockID: "cluster:1"), false)
        XCTAssertNil(store.disclosureChoice(for: keyA))
        XCTAssertEqual(store.disclosureChoice(for: keyB), true)
        XCTAssertNil(store.activeBulkToolFoldTarget(for: tabB, workspaceID: workspaceID))

        store.setBlockDisclosureChoice(true, workspaceID: workspaceID, tabID: tabA, blockID: "cluster:1")
        XCTAssertEqual(store.blockDisclosureChoice(workspaceID: workspaceID, tabID: tabA, blockID: "cluster:1"), true)

        store.setAllToolDisclosures(expanded: true, workspaceID: workspaceID, tabID: tabA)
        XCTAssertEqual(store.activeBulkToolFoldTarget(for: tabA, workspaceID: workspaceID), true)
        XCTAssertEqual(store.blockDisclosureChoice(workspaceID: workspaceID, tabID: tabA, blockID: "cluster:1"), true)

        store.clearDisclosureChoices(for: tabA, workspaceID: workspaceID)
        XCTAssertNil(store.activeBulkToolFoldTarget(for: tabA, workspaceID: workspaceID))
        XCTAssertNil(store.blockDisclosureChoice(workspaceID: workspaceID, tabID: tabA, blockID: "cluster:1"))
    }

    func testBulkFoldingOnlyChangesToolCardsWithinTheOriginatingWorkspace() {
        let store = AgentTranscriptUIStore()
        let workspace = UUID(), other = UUID(), tab = UUID()
        func choice(_ workspaceID: UUID, _ control: String, isTool: Bool) -> Binding<Bool> {
            AgentTranscriptDisclosureScope(
                store: store, workspaceID: workspaceID, tabID: tab, itemID: UUID(), isTool: isTool
            ).binding(for: control, fallback: .constant(false))
        }
        let tool = choice(workspace, "BashResultCard", isTool: true)
        let assistant = choice(workspace, "CollapsibleAssistantTranscriptContent", isTool: false)
        let decision = choice(workspace, "AgentDelegationDecisionDisclosure", isTool: false)
        let untouched = choice(workspace, "Assistant", isTool: false)
        let sibling = choice(other, "BashResultCard", isTool: true)
        for binding in [tool, assistant, sibling] {
            binding.wrappedValue = true
        }
        decision.wrappedValue = false
        store.disclosures.setBlockDisclosureChoice(true, workspaceID: other, tabID: tab, blockID: "block")

        store.disclosures.setAllToolDisclosures(expanded: false, workspaceID: workspace, tabID: tab)
        XCTAssertFalse(tool.wrappedValue)
        XCTAssertTrue(assistant.wrappedValue)
        XCTAssertTrue(sibling.wrappedValue)
        XCTAssertEqual(store.disclosures.blockDisclosureChoice(workspaceID: other, tabID: tab, blockID: "block"), true)
        tool.wrappedValue = true
        XCTAssertTrue(tool.wrappedValue)

        store.disclosures.setAllToolDisclosures(expanded: true, workspaceID: workspace, tabID: tab)
        XCTAssertTrue(tool.wrappedValue)
        XCTAssertFalse(decision.wrappedValue)
        XCTAssertFalse(store.disclosures.summary(for: tab, workspaceID: workspace).hasFoldedContent)
        store.disclosures.clearDisclosureChoices(for: tab, workspaceID: workspace)
        XCTAssertTrue(sibling.wrappedValue)
        XCTAssertEqual(store.disclosures.blockDisclosureChoice(workspaceID: other, tabID: tab, blockID: "block"), true)
        XCTAssertFalse(untouched.wrappedValue)
        tool.wrappedValue = false
        XCTAssertFalse(tool.wrappedValue)
    }

    func testSummaryOnlyToolResultWithArgsOrSummaryRemainsInspectable() {
        let summaryOnlyWithArgs = AgentChatItem(
            id: UUID(),
            timestamp: Date(),
            kind: .toolResult,
            text: "",
            toolName: "read_file",
            toolArgsJSON: #"{"path":"Sources/App.swift"}"#,
            toolResultJSON: #"{"summary_only":true,"summary_text":"App.swift • Lines 1-40"}"#,
            sequenceIndex: 1
        )
        XCTAssertFalse(toolResultHasPayload(summaryOnlyWithArgs))
        XCTAssertTrue(toolResultHasInspectableContent(summaryOnlyWithArgs))

        let summaryOnlyWithoutArgs = AgentChatItem(
            id: UUID(),
            timestamp: Date(),
            kind: .toolResult,
            text: "",
            toolName: "read_file",
            toolArgsJSON: nil,
            toolResultJSON: #"{"summary_only":true,"summary_text":"Compacted"}"#,
            sequenceIndex: 2
        )
        XCTAssertTrue(toolResultHasInspectableContent(summaryOnlyWithoutArgs))

        let emptyToolResult = AgentChatItem(
            id: UUID(),
            timestamp: Date(),
            kind: .toolResult,
            text: "",
            toolName: "read_file",
            toolArgsJSON: nil,
            toolResultJSON: #"{"summary_only":true}"#,
            sequenceIndex: 3
        )
        XCTAssertFalse(toolResultHasInspectableContent(emptyToolResult))
    }

    func testDefaultTailWindowRetainsMediumSessionsWithoutPrematureCollapse() {
        func makeCompletedTurns(count: Int) -> AgentTranscript {
            var items: [AgentChatItem] = []
            items.reserveCapacity(count * 2)
            var sequence = 1
            for index in 0 ..< count {
                items.append(AgentChatItem.user("Prompt \(index)", sequenceIndex: sequence))
                sequence += 1
                items.append(AgentChatItem.assistant("Answer \(index)", sequenceIndex: sequence))
                sequence += 1
            }
            return AgentTranscriptIO.buildTranscript(
                from: items,
                terminalState: .completed,
                nextSequenceIndex: sequence,
                compact: false
            )
        }

        let sixtyTurns = makeCompletedTurns(count: 60)
        let sixtyProjection = AgentTranscriptProjectionBuilder.build(from: sixtyTurns)
        let sixtyWindow = AgentTranscriptProjectionBuilder.tailWindowedProjection(
            from: sixtyProjection,
            transcript: sixtyTurns,
            isExpanded: false
        )
        XCTAssertFalse(
            sixtyWindow.workingBlocks.contains(where: { $0.kind == .collapsedHistoryRange }),
            "60 completed turns should load without collapsing into a hidden-history banner"
        )

        let oneFortyTurns = makeCompletedTurns(count: 140)
        let oneFortyProjection = AgentTranscriptProjectionBuilder.build(from: oneFortyTurns)
        let oneFortyWindow = AgentTranscriptProjectionBuilder.tailWindowedProjection(
            from: oneFortyProjection,
            transcript: oneFortyTurns,
            isExpanded: false
        )
        let collapsedBlock = oneFortyWindow.workingBlocks.first(where: { $0.kind == .collapsedHistoryRange })
        XCTAssertEqual(collapsedBlock?.collapsedHistoryRange?.hiddenTurnCount, 20)
    }

    func testOverlayButtonStoreTracksAllNavigationControlsWithoutRedundantPublishes() {
        let store = AgentTranscriptScrollOverlayButtonStore()
        let firstChangeCount = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = (
                store.showScrollToBottom,
                store.showScrollToTop,
                store.canHopToPreviousResponse,
                store.canHopToNextResponse,
                store.hasExpandableToolContent,
                store.areToolsBulkFolded,
                store.showStressForceDetach
            )
        } onChange: {
            firstChangeCount.withLock { $0 += 1 }
        }

        store.update(
            showScrollToBottom: true,
            showScrollToTop: true,
            canHopToPreviousResponse: true,
            canHopToNextResponse: false,
            hasExpandableToolContent: true,
            areToolsBulkFolded: false,
            showStressForceDetach: false
        )
        XCTAssertEqual(firstChangeCount.withLock { $0 }, 1)
        XCTAssertTrue(store.showScrollToTop)
        XCTAssertTrue(store.showScrollToBottom)
        XCTAssertTrue(store.canHopToPreviousResponse)
        XCTAssertFalse(store.canHopToNextResponse)
        XCTAssertTrue(store.hasExpandableToolContent)
        XCTAssertFalse(store.areToolsBulkFolded)

        let redundantChangeCount = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = (
                store.showScrollToBottom,
                store.showScrollToTop,
                store.canHopToPreviousResponse,
                store.canHopToNextResponse,
                store.hasExpandableToolContent,
                store.areToolsBulkFolded,
                store.showStressForceDetach
            )
        } onChange: {
            redundantChangeCount.withLock { $0 += 1 }
        }

        store.update(
            showScrollToBottom: true,
            showScrollToTop: true,
            canHopToPreviousResponse: true,
            canHopToNextResponse: false,
            hasExpandableToolContent: true,
            areToolsBulkFolded: false,
            showStressForceDetach: false
        )
        XCTAssertEqual(redundantChangeCount.withLock { $0 }, 0)
    }

    func testTranscriptRailRemainsAvailableForArchivedOnlyContentAndTracksThePane() {
        var snapshot = AgentTranscriptUISnapshot.empty
        XCTAssertFalse(snapshot.showsNavigationRail)
        snapshot.archivedBlocks = [
            .init(
                id: "archived", kind: .standaloneAssistant, turnID: UUID(), retentionTier: .archived,
                rows: [.assistant("Saved answer", sequenceIndex: 1)], isArchived: true
            )
        ]
        snapshot.panePresentation = .transcript
        XCTAssertTrue(snapshot.presentation.visibleBlocks.isEmpty)
        XCTAssertTrue(snapshot.showsNavigationRail)

        let controls = AgentTranscriptScrollOverlayButtonStore()
        controls.update(showScrollToBottom: false, hasExpandableToolContent: true, areToolsBulkFolded: true, showStressForceDetach: false)
        XCTAssertTrue(controls.areToolsBulkFolded)
        XCTAssertTrue(controls.hasExpandableToolContent)
        controls.update(showScrollToBottom: false, showStressForceDetach: false)
        XCTAssertFalse(controls.hasExpandableToolContent)
        XCTAssertTrue(snapshot.showsNavigationRail)

        snapshot.panePresentation = .restoring
        XCTAssertFalse(snapshot.showsNavigationRail)
        snapshot.panePresentation = .welcome
        XCTAssertFalse(snapshot.showsNavigationRail)
    }

    func testExpandAllThenFoldToolsKeepsTheSameMountedAssistantOpen() {
        let store = AgentTranscriptUIStore()
        let workspace = UUID(), tab = UUID()
        let assistant = AgentTranscriptDisclosureScope(store: store, workspaceID: workspace, tabID: tab, itemID: UUID())
        let tool = AgentTranscriptDisclosureScope(store: store, workspaceID: workspace, tabID: tab, itemID: UUID(), isTool: true)
        var local = true
        let reply = assistant.binding(
            for: AgentTranscriptDisclosureStore.assistantMessage, fallback: Binding(get: { local }, set: { local = $0 })
        )
        let card = tool.binding(for: "ReadFileResultCard", fallback: .constant(false))
        let choices = store.disclosures
        XCTAssertTrue(reply.wrappedValue)
        XCTAssertFalse(choices.summary(for: tab, workspaceID: workspace).hasFoldedContent)
        reply.wrappedValue = false
        XCTAssertFalse(reply.wrappedValue)
        XCTAssertTrue(choices.summary(for: tab, workspaceID: workspace).hasFoldedContent)
        XCTAssertFalse(choices.summary(for: tab, workspaceID: workspace).hasFoldedBlocks)
        choices.setAllToolDisclosures(expanded: true, workspaceID: workspace, tabID: tab)
        XCTAssertTrue(reply.wrappedValue)
        XCTAssertTrue(card.wrappedValue)
        XCTAssertFalse(choices.summary(for: tab, workspaceID: workspace).hasFoldedContent)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = choices.blockDisclosureChoice(workspaceID: workspace, tabID: tab, blockID: "activity")
        } onChange: {
            changes.withLock { $0 += 1 }
        }
        choices.setAllToolDisclosures(expanded: false, workspaceID: workspace, tabID: tab)
        XCTAssertEqual(changes.withLock { $0 }, 1)
        XCTAssertTrue(reply.wrappedValue)
        XCTAssertFalse(card.wrappedValue)
        XCTAssertTrue(choices.summary(for: tab, workspaceID: workspace).hasFoldedBlocks)
        XCTAssertTrue(choices.isFoldedByToolCommand(workspaceID: workspace, tabID: tab, blockID: "activity"))
        choices.setBlockDisclosureChoice(false, workspaceID: workspace, tabID: tab, blockID: "activity")
        XCTAssertFalse(choices.isFoldedByToolCommand(workspaceID: workspace, tabID: tab, blockID: "activity"))
        reply.wrappedValue = false
        XCTAssertFalse(reply.wrappedValue)
    }

    func testWindowsShareFoldsWithoutSharingTranscriptsAndRestoreEditsMadeDuringLoad() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("disclosures.json")
        let workspace = UUID(), tab = UUID(), second = UUID()
        let choices = AgentTranscriptDisclosureStore(persistenceURL: url)
        let a = AgentModeUIFacades(disclosures: choices).transcript
        let b = AgentModeUIFacades(disclosures: choices).transcript
        XCTAssertFalse(a === b)
        let item = UUID()
        func reply(in store: AgentTranscriptUIStore) -> Binding<Bool> {
            AgentTranscriptDisclosureScope(
                store: store, workspaceID: workspace, tabID: tab, itemID: item
            ).binding(for: AgentTranscriptDisclosureStore.assistantMessage, fallback: .constant(true))
        }
        reply(in: a).wrappedValue = false
        XCTAssertFalse(reply(in: b).wrappedValue)
        b.disclosures.setBlockDisclosureChoice(false, workspaceID: workspace, tabID: second, blockID: "group")
        await choices.waitForPersistence()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let restored = AgentTranscriptDisclosureStore(persistenceURL: url)
        // These operations run before the initial load can publish on the main actor.
        restored.setAllToolDisclosures(expanded: false, workspaceID: workspace, tabID: second)
        restored.setBlockDisclosureChoice(true, workspaceID: workspace, tabID: second, blockID: "group")
        await restored.waitForPersistence()
        let restoredWindow = AgentTranscriptUIStore(disclosures: restored)
        XCTAssertFalse(reply(in: restoredWindow).wrappedValue)
        XCTAssertTrue(restored.summary(for: tab, workspaceID: workspace).hasFoldedContent)
        XCTAssertEqual(restored.blockDisclosureChoice(workspaceID: workspace, tabID: second, blockID: "group"), true)
        XCTAssertEqual(restored.blockDisclosureChoice(workspaceID: workspace, tabID: second, blockID: "other"), false)
        restored.setAllToolDisclosures(expanded: true, workspaceID: workspace, tabID: tab)
        await restored.waitForPersistence()

        let final = AgentTranscriptDisclosureStore(persistenceURL: url)
        await final.waitForPersistence()
        XCTAssertTrue(reply(in: AgentTranscriptUIStore(disclosures: final)).wrappedValue)
        XCTAssertFalse(final.summary(for: tab, workspaceID: workspace).hasFoldedContent)
        XCTAssertEqual(final.activeBulkToolFoldTarget(for: second, workspaceID: workspace), false)
        XCTAssertEqual(final.blockDisclosureChoice(workspaceID: workspace, tabID: second, blockID: "group"), true)
    }

    func testUnreadableDisclosureStateIsNotOverwrittenByEarlyClicks() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let newer = Data(#"{"version":2,"order":[],"tabs":[],"future":true}"#.utf8)
        try newer.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let choices = AgentTranscriptDisclosureStore(persistenceURL: url)
        let tab = UUID()
        choices.setAllToolDisclosures(expanded: false, workspaceID: nil, tabID: tab)
        await choices.waitForPersistence()
        XCTAssertEqual(choices.activeBulkToolFoldTarget(for: tab, workspaceID: nil), false)
        XCTAssertEqual(try Data(contentsOf: url), newer)
    }

    func testInteractiveColdLoadRetainsExpandableGroupedHistorySections() {
        var items: [AgentChatItem] = [.user("Investigate", sequenceIndex: 0)]
        var seq = 1
        for index in 0 ..< 30 {
            let invocationID = UUID()
            items.append(.toolCall(name: "read_file", invocationID: invocationID, argsJSON: #"{"path":"File\#(index).swift"}"#, sequenceIndex: seq))
            seq += 1
            items.append(.toolResult(name: "read_file", invocationID: invocationID, resultJSON: #"{"content":"ok"}"#, sequenceIndex: seq))
            seq += 1
        }
        items.append(.assistant("Done investigating.", sequenceIndex: seq))

        let transcript = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed, compact: false)
        let interactiveCold = AgentSessionTranscriptBuilder.buildTranscriptPresentation(
            from: transcript,
            sourceItems: items,
            selectedAgent: .codexExec,
            previousPerformanceSnapshot: .empty,
            isCompressedHistoryRevealed: true,
            isColdLoad: true,
            degradeCollapsedBlocksOnColdLoad: false
        ).projection

        let groupedBlocks = interactiveCold.workingBlocks.filter { $0.kind == .groupedHistory }
        XCTAssertFalse(groupedBlocks.isEmpty)
        XCTAssertTrue(
            groupedBlocks.allSatisfy(\.supportsActivityExpansion),
            "Interactive cold load must preserve grouped history sections so first load never forces collapsed summary-only blocks"
        )
    }
}

@MainActor
final class AppKitTranscriptEngineTests: XCTestCase {
    private func makeDescriptors(count: Int, blockPrefix: String = "block", estimatedHeight: CGFloat = 80) -> [AppKitTranscriptRowDescriptor] {
        (0 ..< count).map { idx in
            let blockID = "\(blockPrefix)-\(idx)"
            return AppKitTranscriptRowDescriptor(
                id: .entry(.block(blockID)),
                blockID: blockID,
                topSpacing: 12,
                estimatedHeight: estimatedHeight
            )
        }
    }

    func testVisibleIndexRangeVirtualizesLargeTranscriptToSmallWindow() {
        var engine = AppKitTranscriptLayoutEngine()
        let rows = makeDescriptors(count: 1000, estimatedHeight: 80)
        let targetY = engine.updateRows(
            rows,
            bottomClearance: 60,
            contentWidth: 600,
            viewportHeight: 600,
            currentVisibleMinY: 0,
            isFollowingLiveBottom: true
        )

        XCTAssertEqual(targetY, engine.maxScrollY(viewportHeight: 600))
        let visible = engine.visibleIndexRange(visibleMinY: targetY, viewportHeight: 600)
        XCTAssertGreaterThan(visible.count, 0)
        XCTAssertLessThan(visible.count, 30, "1,000-row transcript should only mount visible + overscan rows")
        XCTAssertEqual(visible.upperBound, rows.count, "Following bottom should mount through the final row")
    }

    func testUpwardScrollImmediatelyDetachesLiveFollowAndNeverSnapsBack() {
        var follow = AppKitTranscriptScrollFollowState()
        XCTAssertTrue(follow.isFollowingLiveBottom)

        follow.noteUserScroll(
            oldOriginY: 2000,
            newOriginY: 1996,
            wheelDeltaY: 4,
            contentHeight: 2600,
            viewportHeight: 600
        )
        XCTAssertFalse(follow.isFollowingLiveBottom, "Scrolling up by even a few points must detach immediately")

        follow.noteUserScroll(
            oldOriginY: 1500,
            newOriginY: 1650,
            wheelDeltaY: -150,
            contentHeight: 2600,
            viewportHeight: 600
        )
        XCTAssertFalse(follow.isFollowingLiveBottom)

        follow.noteUserScroll(
            oldOriginY: 1900,
            newOriginY: 1992,
            wheelDeltaY: -92,
            contentHeight: 2600,
            viewportHeight: 600
        )
        XCTAssertTrue(follow.isFollowingLiveBottom)
    }

    func testMeasuringRowAboveViewportCompensatesScrollOriginSynchronously() throws {
        var engine = AppKitTranscriptLayoutEngine()
        let rows = makeDescriptors(count: 50, estimatedHeight: 80)
        _ = engine.updateRows(
            rows,
            bottomClearance: 60,
            contentWidth: 600,
            viewportHeight: 500,
            currentVisibleMinY: 0,
            isFollowingLiveBottom: false
        )

        let readingOriginY: CGFloat = 1800
        let anchorBefore = try XCTUnwrap(engine.firstVisibleAnchor(visibleMinY: readingOriginY))
        let result = engine.recordMeasuredHeight(
            740,
            for: rows[5].id,
            viewportHeight: 500,
            currentVisibleMinY: readingOriginY,
            isFollowingLiveBottom: false
        )
        XCTAssertTrue(result.didChange)
        XCTAssertEqual(result.adjustedVisibleMinY, readingOriginY + 660, accuracy: 0.5)

        let anchorAfter = try XCTUnwrap(engine.firstVisibleAnchor(visibleMinY: result.adjustedVisibleMinY))
        XCTAssertEqual(anchorAfter.rowID, anchorBefore.rowID)
        XCTAssertEqual(anchorAfter.offsetFromViewportTop, anchorBefore.offsetFromViewportTop, accuracy: 0.5)
    }

    func testMeasuringStraddlingRowGrowthDoesNotJumpReadingPosition() {
        var engine = AppKitTranscriptLayoutEngine()
        let rows = makeDescriptors(count: 20, estimatedHeight: 200)
        _ = engine.updateRows(
            rows,
            bottomClearance: 60,
            contentWidth: 600,
            viewportHeight: 500,
            currentVisibleMinY: 0,
            isFollowingLiveBottom: false
        )

        let readingOriginY = engine.rowOrigins[4] + 80
        let result = engine.recordMeasuredHeight(
            600,
            for: rows[4].id,
            viewportHeight: 500,
            currentVisibleMinY: readingOriginY,
            isFollowingLiveBottom: false
        )
        XCTAssertTrue(result.didChange)
        XCTAssertEqual(
            result.adjustedVisibleMinY,
            readingOriginY,
            accuracy: 0.5,
            "Growing a row that straddles the top of the viewport must not shift the user's current reading position"
        )
    }

    func testPrependingOlderHistoryPreservesExactVisualReadingAnchor() throws {
        var engine = AppKitTranscriptLayoutEngine()
        let initialRows = makeDescriptors(count: 30, blockPrefix: "new", estimatedHeight: 80)
        _ = engine.updateRows(
            initialRows,
            bottomClearance: 60,
            contentWidth: 600,
            viewportHeight: 500,
            currentVisibleMinY: 0,
            isFollowingLiveBottom: false
        )

        let readingY: CGFloat = 400
        let anchorBefore = try XCTUnwrap(engine.firstVisibleAnchor(visibleMinY: readingY))
        let olderRows = makeDescriptors(count: 20, blockPrefix: "old", estimatedHeight: 80)
        let adjustedY = engine.updateRows(
            olderRows + initialRows,
            bottomClearance: 60,
            contentWidth: 600,
            viewportHeight: 500,
            currentVisibleMinY: readingY,
            isFollowingLiveBottom: false
        )

        XCTAssertGreaterThan(adjustedY, readingY + 1500)
        let anchorAfter = try XCTUnwrap(engine.firstVisibleAnchor(visibleMinY: adjustedY))
        XCTAssertEqual(anchorAfter.rowID, anchorBefore.rowID)
        XCTAssertEqual(anchorAfter.offsetFromViewportTop, anchorBefore.offsetFromViewportTop, accuracy: 0.5)
    }

    func testStreamingTailGrowthWhileDetachedDoesNotMoveViewport() {
        var engine = AppKitTranscriptLayoutEngine()
        let rows = makeDescriptors(count: 40, estimatedHeight: 80)
        _ = engine.updateRows(
            rows,
            bottomClearance: 60,
            contentWidth: 600,
            viewportHeight: 500,
            currentVisibleMinY: 0,
            isFollowingLiveBottom: false
        )

        let detachedY: CGFloat = 600
        let result = engine.recordMeasuredHeight(
            900,
            for: rows[39].id,
            viewportHeight: 500,
            currentVisibleMinY: detachedY,
            isFollowingLiveBottom: false
        )
        XCTAssertTrue(result.didChange)
        XCTAssertEqual(result.adjustedVisibleMinY, detachedY, accuracy: 0.5)
    }

    func testScrollOffsetForOffscreenBlockReturnsExactTarget() {
        var engine = AppKitTranscriptLayoutEngine()
        let rows = makeDescriptors(count: 200, estimatedHeight: 100)
        _ = engine.updateRows(
            rows,
            bottomClearance: 60,
            contentWidth: 600,
            viewportHeight: 500,
            currentVisibleMinY: 0,
            isFollowingLiveBottom: true
        )

        let targetOffset = engine.scrollOffsetForBlock(id: "block-10", placement: .top, viewportHeight: 500)
        XCTAssertNotNil(targetOffset)
        XCTAssertEqual(targetOffset ?? -1, engine.rowOrigins[10] - AppKitTranscriptLayoutMetrics.topInset, accuracy: 0.5)
    }

    func testTabPoolReusesLiveScrollViewAcrossTabSwitchesWithoutReloading() {
        let pool = AppKitTranscriptTabPool()
        let tabA = UUID()
        let tabB = UUID()

        let instanceA1 = pool.activateTab(tabA)
        instanceA1.documentView.detachFromLiveBottom()
        let instanceB = pool.activateTab(tabB)
        XCTAssertFalse(instanceA1 === instanceB)

        let instanceA2 = pool.activateTab(tabA)
        XCTAssertTrue(instanceA1 === instanceA2, "Switching back to a recent tab must reuse the live scroll view instance")
        XCTAssertFalse(instanceA2.documentView.followState.isFollowingLiveBottom)
    }

    func testTrailingGutterClearsNavigationRailWidth() {
        let railOccupiedWidth: CGFloat = 28 + 10
        XCTAssertGreaterThanOrEqual(
            AppKitTranscriptLayoutMetrics.trailingGutter,
            railOccupiedWidth + 12,
            "Trailing gutter must leave clear breathing room between transcript content/buttons and navigation rail"
        )
    }

    func testDelegationApprovalRowSupportsZeroHeightWhenEmptyAndExpandsWhenActive() {
        var engine = AppKitTranscriptLayoutEngine()
        let rows: [AppKitTranscriptRowDescriptor] = [
            .init(id: .entry(.block("u-1")), blockID: "u-1", topSpacing: 12, estimatedHeight: 60),
            .init(id: .delegationApproval, blockID: nil, topSpacing: 0, estimatedHeight: 0)
        ]
        _ = engine.updateRows(
            rows,
            bottomClearance: 60,
            contentWidth: 600,
            viewportHeight: 500,
            currentVisibleMinY: 0,
            isFollowingLiveBottom: true
        )
        XCTAssertEqual(engine.rowHeights[1], 0, "Empty delegation approval slot must not occupy space")

        let measured = engine.recordMeasuredHeight(
            180,
            for: .delegationApproval,
            viewportHeight: 500,
            currentVisibleMinY: 0,
            isFollowingLiveBottom: true
        )
        XCTAssertTrue(measured.didChange)
        XCTAssertEqual(engine.rowHeights[1], 180)
    }

    func testTabPoolPreservesHistoryStateAcrossTabSwitchesAndPrunesClosedTabs() {
        let pool = AppKitTranscriptTabPool()
        let tabA = UUID()
        let tabB = UUID()

        _ = pool.activateTab(tabA)
        pool.showCompressedHistoryByTabID[tabA] = true
        pool.isTranscriptWindowExpandedByTabID[tabA] = true

        _ = pool.activateTab(tabB)
        XCTAssertNil(pool.showCompressedHistoryByTabID[tabB])

        _ = pool.activateTab(tabA)
        XCTAssertEqual(pool.showCompressedHistoryByTabID[tabA], true)
        XCTAssertEqual(pool.isTranscriptWindowExpandedByTabID[tabA], true)

        _ = pool.activateTab(tabB)
        pool.pruneClosedTabs(keeping: [tabB])
        XCTAssertNil(pool.showCompressedHistoryByTabID[tabA])
        XCTAssertNil(pool.isTranscriptWindowExpandedByTabID[tabA])
    }

    func testNewSnapshotWithMatchingIDsAndLengthsRefreshesTheHostedCellAndDropsQueuedOldHeight() async throws {
        let scroll = TranscriptNSScrollView(frame: NSRect(x: 0, y: 0, width: 580, height: 480))
        let doc = AppKitTranscriptDocumentView(scrollView: scroll)
        scroll.documentView = doc
        // Settle the scroller gutter before comparing builds at a fixed width.
        scroll.layoutSubtreeIfNeeded()
        let rows = makeDescriptors(count: 1)
        let id = rows[0].id
        let first = UUID()
        var builds = 0
        func render(_ height: CGFloat, _ revision: UUID) {
            doc.update(descriptors: rows, bottomClearance: 0, hasLoadableOlderHistory: false, renderRevision: revision) { _ in
                builds += 1
                return AnyView(Color.clear.frame(height: height))
            }
        }
        render(60, first)
        let cell = try XCTUnwrap(doc.subviews.compactMap { $0 as? TranscriptRowCellView }.first)
        XCTAssertEqual(doc.layoutEngine.measuredWidth, doc.currentContentWidth)
        XCTAssertEqual(doc.mountedCellFrame(for: id)?.height, 60)
        render(60, first)
        XCTAssertEqual(builds, 1, "An unchanged snapshot must not rebuild the row")
        cell.onMeasuredHeightChanged?(id, 190)
        render(124, UUID())
        XCTAssertEqual(doc.mountedCellFrame(for: id)?.height, 124)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(doc.mountedCellFrame(for: id)?.height, 124, "The superseded measurement must not overwrite the new row")
        XCTAssertTrue(cell.superview === doc, "Keep the hosting controller when updating a stable row")
    }

    func testPendingSendRevealRequiresMountedDestinationAndOnlyFollowsOnce() {
        let pool = AppKitTranscriptTabPool()
        let tab = UUID(), send = UUID()
        let owner = AppKitTranscriptTabPool.PresentationIdentity(scope: nil, sessionID: UUID())
        let scope = AgentModeChatDetailView.BottomRevealScope(
            mount: .init(tabID: tab, revision: 3, hasTranscript: true),
            target: .init(owner: .awaitingOwner(workspaceID: UUID()), tabID: tab, sessionActivationGeneration: 1, scope: nil)
        )
        let request = AgentModeChatDetailView.PendingSendReveal(scope: scope, submissionID: send)
        let host = AppKitTranscriptHostView(frame: NSRect(x: 0, y: 0, width: 540, height: 360))
        let rows = makeDescriptors(count: 12)
        let pending = AppKitTranscriptRowDescriptor(id: .pendingSubmission(send), blockID: nil, topSpacing: 12, estimatedHeight: 84)
        func mount(_ id: UUID, history: Bool = true, includePending: Bool = true) -> AppKitTranscriptDocumentView {
            let instance = pool.activateTab(id, identity: owner, presentingHistory: history)
            host.attachScrollView(for: instance)
            let doc = instance.documentView
            doc.update(descriptors: includePending ? rows + [pending] : rows, bottomClearance: 0, hasLoadableOlderHistory: false) { _ in
                AnyView(Color.clear.frame(height: 80))
            }
            doc.scrollToTop(animated: false)
            return doc
        }
        func reveal(_ identity: AppKitTranscriptTabPool.PresentationIdentity) {
            pool.revealPendingSend(request, identity: identity, currentScope: scope, activeTabID: tab, destinationTabID: tab)
        }

        let old = mount(UUID())
        reveal(owner)
        XCTAssertFalse(old.followState.isFollowingLiveBottom)
        let placeholder = mount(tab, history: false)
        reveal(owner)
        XCTAssertFalse(placeholder.followState.isFollowingLiveBottom)
        let empty = mount(tab, includePending: false)
        reveal(owner)
        XCTAssertFalse(empty.followState.isFollowingLiveBottom)
        let document = mount(tab)
        reveal(.init(scope: nil, sessionID: UUID()))
        XCTAssertTrue(pool.lastPresentedPendingSendByTab.isEmpty)
        XCTAssertGreaterThan(document.currentMetricsReport().scrollMetrics.distanceToBottom, 100)
        reveal(owner)
        XCTAssertEqual(pool.lastPresentedPendingSendByTab, [tab: send])
        XCTAssertEqual(document.currentMetricsReport().scrollMetrics.distanceToBottom, 0, accuracy: 1)
        document.scrollToTop(animated: false)
        reveal(owner)
        XCTAssertFalse(document.followState.isFollowingLiveBottom)
        XCTAssertEqual(document.currentVisibleMinY, 0, accuracy: 1)
    }

    func testLoadingOlderHistoryDetachesFittingDocumentBeforeStreamingResumes() {
        let scroll = TranscriptNSScrollView(frame: NSRect(x: 0, y: 0, width: 540, height: 460))
        let doc = AppKitTranscriptDocumentView(scrollView: scroll)
        scroll.documentView = doc
        let retained = makeDescriptors(count: 3)
        let banner = AppKitTranscriptRowDescriptor(id: .historyBanner, blockID: nil, topSpacing: 0, estimatedHeight: 44)
        func render(_ rows: [AppKitTranscriptRowDescriptor], canLoad: Bool) {
            doc.update(descriptors: rows, bottomClearance: 0, hasLoadableOlderHistory: canLoad) { _ in
                AnyView(Color.clear.frame(height: 80))
            }
        }
        render([banner] + retained, canLoad: true)
        XCTAssertTrue(doc.followState.isFollowingLiveBottom)
        XCTAssertEqual(doc.currentVisibleMinY, 0, accuracy: 1)
        doc.prepareHistoryPrepend()
        let expanded = makeDescriptors(count: 12, blockPrefix: "older") + retained
        render(expanded, canLoad: false)
        let position = doc.currentVisibleMinY
        XCTAssertGreaterThan(position, 500)
        XCTAssertFalse(doc.followState.isFollowingLiveBottom)
        render(expanded + makeDescriptors(count: 4, blockPrefix: "later"), canLoad: false)
        XCTAssertEqual(doc.currentVisibleMinY, position, accuracy: 1)
        XCTAssertGreaterThan(doc.currentMetricsReport().scrollMetrics.distanceToBottom, 200)
    }

    func testRemovingBannerAndCollapsedRangeAnchorsFirstRetainedMessageThroughRemeasurement() throws {
        let scroll = TranscriptNSScrollView(frame: NSRect(x: 0, y: 0, width: 540, height: 460))
        let doc = AppKitTranscriptDocumentView(scrollView: scroll)
        scroll.documentView = doc
        let retained = makeDescriptors(count: 12)
        let banner = AppKitTranscriptRowDescriptor(id: .historyBanner, blockID: nil, topSpacing: 0, estimatedHeight: 44)
        let collapsed = makeDescriptors(count: 1, blockPrefix: "collapsed")
        func render(_ rows: [AppKitTranscriptRowDescriptor], canLoad: Bool) {
            doc.update(descriptors: rows, bottomClearance: 0, hasLoadableOlderHistory: canLoad) { _ in
                AnyView(Color.clear.frame(height: 80))
            }
        }
        render([banner] + collapsed + retained, canLoad: true)
        doc.scrollToTop(animated: false)
        let before = try XCTUnwrap(doc.mountedCellFrame(for: retained[0].id)).minY
        doc.prepareHistoryPrepend()
        render(makeDescriptors(count: 16, blockPrefix: "older", estimatedHeight: 35) + retained, canLoad: false)
        let after = try XCTUnwrap(doc.mountedCellFrame(for: retained[0].id)).minY
        XCTAssertGreaterThan(doc.currentVisibleMinY, 800)
        XCTAssertEqual(after - doc.currentVisibleMinY, before, accuracy: 1)
    }

    func testEvictedTabRestoresAfterRowsArriveAndReboundTabStartsClean() {
        let pool = AppKitTranscriptTabPool()
        let tabID = UUID()
        let owner = AppKitTranscriptTabPool.PresentationIdentity(scope: nil, sessionID: UUID())
        let host = AppKitTranscriptHostView(frame: NSRect(x: 0, y: 0, width: 540, height: 500))
        let rows = makeDescriptors(count: 180)
        func open() -> AppKitTranscriptDocumentView {
            let instance = pool.activateTab(tabID, identity: owner)
            host.attachScrollView(for: instance)
            let doc = instance.documentView
            doc.update(descriptors: rows, bottomClearance: 0, hasLoadableOlderHistory: false) { _ in
                AnyView(Color.clear.frame(height: 80))
            }
            return doc
        }
        let original = open()
        original.restoreSavedOffset(1080, isFollowingLiveBottom: false)
        XCTAssertEqual(original.currentVisibleMinY, 1080, accuracy: 1)
        pool.showCompressedHistoryByTabID[tabID] = true
        for _ in 0 ..< AppKitTranscriptLayoutMetrics.maxLiveTabsInMemory {
            _ = pool.activateTab(UUID())
        }
        let loading = pool.activateTab(tabID, identity: owner, presentingHistory: false)
        host.attachScrollView(for: loading)
        loading.documentView.update(
            descriptors: [.init(id: .runningIndicator, blockID: nil, topSpacing: 0, estimatedHeight: 20)],
            bottomClearance: 0, hasLoadableOlderHistory: false
        ) { _ in AnyView(Text("Starting")) }
        XCTAssertTrue(loading.documentView.followState.isFollowingLiveBottom)
        let restored = open()
        XCTAssertFalse(restored === original)
        XCTAssertFalse(loading.documentView === restored)
        XCTAssertEqual(restored.currentVisibleMinY, 1080, accuracy: 1)
        XCTAssertFalse(restored.followState.isFollowingLiveBottom)
        let rebound = pool.activateTab(tabID, identity: .init(scope: nil, sessionID: UUID()))
        XCTAssertFalse(rebound.documentView === restored)
        XCTAssertTrue(rebound.documentView.followState.isFollowingLiveBottom)
        XCTAssertNil(pool.showCompressedHistoryByTabID[tabID])
        XCTAssertNil(pool.savedState(for: tabID))
    }

    func testRestoringExistingMessagesIsNotANewUserSend() {
        let tabID = UUID()
        let sessionID = UUID()
        let first = UUID()
        func change(_ userID: UUID?, _ session: UUID?) -> AppKitTranscriptSurfaceView.PresentationChangeKey {
            .init(
                tabID: tabID, history: session.map { .init(scope: nil, sessionID: $0) }, latestUserID: userID,
                revision: 1, isCompressedHistoryRevealed: false, isTranscriptWindowExpanded: false,
                visibleBlockCount: 1, visibleRowCount: 1, lastRowID: userID, lastRowTextUTF8Count: 12
            )
        }
        let visible = change(first, sessionID)
        XCTAssertFalse(visible.hasNewUserTurn(since: change(nil, nil)))
        XCTAssertFalse(visible.hasNewUserTurn(since: change(UUID(), UUID())))
        XCTAssertFalse(visible.hasNewUserTurn(since: visible))
        XCTAssertTrue(change(UUID(), sessionID).hasNewUserTurn(since: visible))
    }

    func testRejectedRebindPreservesHostedRowsButNewBindingReplacesThem() {
        let pool = AppKitTranscriptTabPool()
        let workspaceID = UUID()
        let tabID = UUID()
        let sessionID = UUID()
        func open(_ generation: UInt64, binding: UUID) -> AppKitTranscriptTabPool.TabInstance {
            let scope = AgentSessionPresentationScope(
                owner: .init(workspaceID: workspaceID, activationEpoch: 1), tabID: tabID,
                sessionIdentity: ObjectIdentifier(pool),
                binding: .init(tabID: tabID, sessionID: sessionID, generation: binding, workspaceID: workspaceID),
                bindingTransitionGeneration: generation
            )
            return pool.activateTab(tabID, identity: .init(scope: scope, sessionID: sessionID))
        }
        let binding = UUID()
        let original = open(1, binding: binding)
        original.documentView.detachFromLiveBottom()
        let refused = open(2, binding: binding)
        XCTAssertTrue(refused === original)
        XCTAssertFalse(refused.documentView.followState.isFollowingLiveBottom)
        XCTAssertFalse(open(3, binding: UUID()) === original)
    }

    func testAppendingToMeasuredShortHistoryDoesNotBuildCachedOffscreenRows() {
        let scroll = TranscriptNSScrollView(frame: NSRect(x: 0, y: 0, width: 540, height: 440))
        let doc = AppKitTranscriptDocumentView(scrollView: scroll)
        scroll.documentView = doc
        // Settle the scroller gutter before comparing builds at a fixed width.
        scroll.layoutSubtreeIfNeeded()
        let rows = makeDescriptors(count: 101)
        var built = Set<AppKitTranscriptRowID>()
        func update(count: Int) {
            doc.update(descriptors: Array(rows.prefix(count)), bottomClearance: 0, hasLoadableOlderHistory: false) { id in
                built.insert(id)
                return AnyView(Color.clear.frame(height: 80))
            }
        }
        update(count: 100)
        XCTAssertEqual(doc.layoutEngine.measuredWidth, doc.currentContentWidth)
        XCTAssertEqual(doc.layoutEngine.cachedHeight(for: rows[0].id), 80)
        XCTAssertNil(doc.mountedCellFrame(for: rows[0].id))
        built.removeAll()
        update(count: 101)
        XCTAssertTrue(built.contains(rows[100].id))
        XCTAssertFalse(built.contains(rows[0].id))
        XCTAssertLessThan(built.count, 15)
    }

    func testDismantlingAnOldHostKeepsTheReparentedDocumentConnected() {
        let pool = AppKitTranscriptTabPool()
        let instance = pool.activateTab(UUID())
        let frame = NSRect(x: 0, y: 0, width: 640, height: 440)
        let first = AppKitTranscriptHostView(frame: frame)
        let second = AppKitTranscriptHostView(frame: frame)
        first.attachScrollView(for: instance)
        second.attachScrollView(for: instance)
        instance.documentView.onMetricsChanged = { _ in }
        first.disconnectHostedDocument()
        XCTAssertTrue(instance.scrollView.superview === second)
        XCTAssertNotNil(instance.documentView.onMetricsChanged)
        second.disconnectHostedDocument()
        XCTAssertNil(instance.documentView.onMetricsChanged)
    }

    func testSuccessiveSinglePointResizesRemeasureWrappedContent() throws {
        let pool = AppKitTranscriptTabPool()
        let instance = pool.activateTab(UUID())
        let doc = instance.documentView
        let rows = makeDescriptors(count: 1)
        doc.setHostFrame(NSRect(x: 0, y: 0, width: 700, height: 500))
        doc.update(descriptors: rows, bottomClearance: 0, hasLoadableOlderHistory: false) { _ in
            AnyView(Text(String(repeating: "A sentence that wraps. ", count: 48)).font(.system(size: 14)))
        }
        let id = rows[0].id
        let first = try XCTUnwrap(doc.mountedCellFrame(for: id))
        for width in stride(from: 699, through: 600, by: -1) {
            doc.setHostFrame(NSRect(x: 0, y: 0, width: CGFloat(width), height: 500))
            doc.handleViewportSizeChanged()
        }
        let last = try XCTUnwrap(doc.mountedCellFrame(for: id))
        XCTAssertEqual(first.width - last.width, 100, accuracy: 0.5)
        XCTAssertGreaterThan(last.height, first.height)
        XCTAssertTrue(doc.followState.isFollowingLiveBottom)
    }

    func testOverestimatedHistoryFinishesMountingTheVisibleRange() async throws {
        let scroll = TranscriptNSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        let doc = AppKitTranscriptDocumentView(scrollView: scroll)
        scroll.documentView = doc
        let rows = makeDescriptors(count: 240, estimatedHeight: 460)
        doc.update(descriptors: rows, bottomClearance: 0, hasLoadableOlderHistory: false) { _ in
            AnyView(Color.clear.frame(height: 40))
        }
        try await AsyncTestWait.waitUntil("overestimated rows fill the visible document") {
            let range = doc.layoutEngine.visibleIndexRange(visibleMinY: doc.currentVisibleMinY, viewportHeight: doc.currentViewportHeight, overscan: 0)
            return range.count >= 11 && range.allSatisfy { doc.mountedCellFrame(for: rows[$0].id) != nil }
        }
        XCTAssertLessThan(doc.subviews.count, 30)
        XCTAssertEqual(doc.currentMetricsReport().scrollMetrics.distanceToBottom, 0, accuracy: 1)
    }

    func testCellMeasuresExactWrappedMultilineHeightWithoutCompressing() {
        let longText = Array(repeating: "This is a realistic multi-line transcript bubble sentence that must wrap cleanly across multiple lines.", count: 10).joined(separator: " ")
        let bubble = AnyView(
            VStack(alignment: .leading, spacing: 6) {
                Text(longText)
                    .font(.system(size: 13))
                    .multilineTextAlignment(.leading)
            }
            .padding(12)
        )
        let rowID = AppKitTranscriptRowID.entry(.block("wrap-1"))
        let cell = TranscriptRowCellView(rootView: bubble)
        cell.configure(rowID: rowID, width: 320, rootView: bubble)

        let wideHeight = cell.measuredHeight(forWidth: 480)
        let narrowHeight = cell.measuredHeight(forWidth: 220)
        XCTAssertGreaterThan(wideHeight, 100, "Multi-line wrapped SwiftUI bubble must measure its full wrapped height, not a single compressed line")
        XCTAssertGreaterThan(narrowHeight, wideHeight + 40, "Narrower width must produce a strictly taller wrapped height")
    }

    func testDocumentViewMountsMultilineCellsWithZeroFrameOverlap() throws {
        let scrollView = TranscriptNSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 800))
        let doc = AppKitTranscriptDocumentView(scrollView: scrollView, isFollowingLiveBottom: false)
        scrollView.documentView = doc
        scrollView.layoutSubtreeIfNeeded()

        let paragraphs = [
            Array(repeating: "First message paragraph with plenty of wrapping lines so height exceeds default estimates.", count: 6).joined(separator: " "),
            Array(repeating: "Second assistant reply with markdown-like text that wraps across several lines and includes a footer.", count: 8).joined(separator: " "),
            Array(repeating: "Third user message bubble with multi-line content.", count: 5).joined(separator: " "),
            Array(repeating: "Fourth assistant summary block with detailed bullet points and code references.", count: 7).joined(separator: " ")
        ]
        let descriptors = paragraphs.indices.map { idx in
            AppKitTranscriptRowDescriptor(
                id: .entry(.block("row-\(idx)")),
                blockID: "row-\(idx)",
                topSpacing: 12,
                estimatedHeight: 40
            )
        }
        doc.update(
            descriptors: descriptors,
            bottomClearance: 60,
            hasLoadableOlderHistory: false
        ) { rowID in
            guard case let .entry(.block(blockID)) = rowID,
                  let idx = Int(blockID.replacingOccurrences(of: "row-", with: "")),
                  paragraphs.indices.contains(idx)
            else { return nil }
            return AnyView(
                VStack(alignment: .leading, spacing: 6) {
                    Text(paragraphs[idx])
                        .font(.system(size: 13))
                        .multilineTextAlignment(.leading)
                }
                .padding(12)
            )
        }

        var previousMaxY: CGFloat = 0
        for (idx, descriptor) in descriptors.enumerated() {
            let frame = try XCTUnwrap(doc.mountedCellFrame(for: descriptor.id), "Expected row \(idx) to be mounted")
            XCTAssertGreaterThan(frame.height, 80, "Row \(idx) should measure its real wrapped height (>80pt), got \(frame.height)")
            if idx > 0 {
                XCTAssertGreaterThanOrEqual(
                    frame.minY,
                    previousMaxY + 11.5,
                    "Row \(idx) minY (\(frame.minY)) overlapped previous row maxY (\(previousMaxY))"
                )
            }
            previousMaxY = frame.maxY
        }
    }

    func testPreviousResponseAtBottomSkipsShortTrailingResponsesAlreadyBelowMaxScrollY() throws {
        var engine = AppKitTranscriptLayoutEngine()
        // 8 rows of 200pt + 2 short trailing responses (100pt each) that both sit inside
        // the bottom 600pt viewport (their `.top` scroll offsets clamp to `maxScrollY`).
        var rows: [AppKitTranscriptRowDescriptor] = []
        for idx in 0 ..< 8 {
            rows.append(.init(
                id: .entry(.block("resp-\(idx)")),
                blockID: "resp-\(idx)",
                topSpacing: 12,
                estimatedHeight: 200
            ))
        }
        rows.append(.init(id: .entry(.block("resp-8")), blockID: "resp-8", topSpacing: 12, estimatedHeight: 100))
        rows.append(.init(id: .entry(.block("resp-9")), blockID: "resp-9", topSpacing: 12, estimatedHeight: 100))

        let viewportHeight: CGFloat = 600
        let bottomY = engine.updateRows(
            rows,
            bottomClearance: 60,
            contentWidth: 600,
            viewportHeight: viewportHeight,
            currentVisibleMinY: 0,
            isFollowingLiveBottom: true
        )
        let responseIDs = rows.compactMap(\.blockID)

        // With viewportHeight=600, bottomY=1384, so resp-7 (1500), resp-8 (1712), and resp-9 (1824)
        // all clamp to bottomY (no-op). ▲ must skip them and jump straight to resp-6 (1288).
        let firstTarget = try XCTUnwrap(engine.previousResponseTargetIndex(
            for: responseIDs,
            visibleMinY: bottomY,
            viewportHeight: viewportHeight,
            isNearBottom: true
        ))
        XCTAssertEqual(firstTarget, 6)
        let firstTargetOffset = try XCTUnwrap(engine.scrollOffsetForBlock(
            id: responseIDs[firstTarget],
            placement: .top,
            viewportHeight: viewportHeight
        ))
        XCTAssertLessThan(firstTargetOffset, bottomY - 2)

        // Repeated ▲ clicks from bottom must keep stepping upward all the way to resp-0 without sticking.
        var currentY = firstTargetOffset
        var visited = [firstTarget]
        while let nextUp = engine.previousResponseTargetIndex(
            for: responseIDs,
            visibleMinY: currentY,
            viewportHeight: viewportHeight,
            isNearBottom: engine.distanceToBottom(visibleMinY: currentY, viewportHeight: viewportHeight) <= 24
        ) {
            let nextOffset = try XCTUnwrap(engine.scrollOffsetForBlock(
                id: responseIDs[nextUp],
                placement: .top,
                viewportHeight: viewportHeight
            ))
            XCTAssertLessThan(nextOffset, currentY - 2)
            currentY = nextOffset
            visited.append(nextUp)
        }
        XCTAssertEqual(visited, [6, 5, 4, 3, 2, 1, 0])
    }
}
