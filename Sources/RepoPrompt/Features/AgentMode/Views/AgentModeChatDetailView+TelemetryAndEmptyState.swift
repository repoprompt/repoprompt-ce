import Combine
import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext
import SwiftUI

extension AgentModeChatDetailView {
    func recordScrollIntent(_ reason: AgentTranscriptScrollReason) {
        #if DEBUG
            guard isStressHarnessEnabled else { return }
            stressTelemetryState.scrollIntentCount += 1
            if reason == .userSendWhilePinned {
                stressTelemetryState.smoothSendScrollCount += 1
            }
            stressTelemetryState.lastScrollIntentReason = String(describing: reason)
            publishStressTelemetrySnapshot()
        #endif
    }

    static let largeStreamingAssistantCharacterThreshold = 12000
    static let largeStreamingAssistantLineThreshold = 220
    static let largeStreamingTelemetryGraceDuration: TimeInterval = 1.5

    var activeStressStreamingAssistantItem: AgentChatItem? {
        transcriptPresentation.visibleRows.reversed().first { item in
            (item.kind == .assistant || item.kind == .assistantInline) && item.isStreaming
        }
    }

    var activeStressStreamingAssistantCharacterCount: Int {
        activeStressStreamingAssistantItem?.text.count ?? 0
    }

    var activeStressStreamingAssistantLineCount: Int {
        Self.streamingAssistantLineCount(activeStressStreamingAssistantItem?.text ?? "")
    }

    var isLargeStressStreamingAssistantActive: Bool {
        guard activeStressStreamingAssistantItem != nil else { return false }
        return activeStressStreamingAssistantCharacterCount >= Self.largeStreamingAssistantCharacterThreshold
            || activeStressStreamingAssistantLineCount >= Self.largeStreamingAssistantLineThreshold
    }

    func isLargeStressStreamingContextActive(now: Date = Date()) -> Bool {
        if isLargeStressStreamingAssistantActive {
            return true
        }
        #if DEBUG
            guard let lastLargeStreamingAssistantActiveAt = stressTelemetryState.lastLargeStreamingAssistantActiveAt else {
                return false
            }
            return now.timeIntervalSince(lastLargeStreamingAssistantActiveAt) <= Self.largeStreamingTelemetryGraceDuration
        #else
            return false
        #endif
    }

    static func streamingAssistantLineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        return text.reduce(into: 1) { count, character in
            if character == "\n" {
                count += 1
            }
        }
    }

    func cancelScrollResponsivenessObservations() {
        userScroll.reset()
        isUserInteractingWithScroll = false
        currentUserScrollPhase = .idle
        cancelPendingBottomScrollOutcome(reason: "cancelAllScrollResponsivenessObservations")
    }

    func isBottomScrollOutcomeContextValid(_ source: AgentTranscriptBottomScrollOutcomeSource) -> Bool {
        guard supportsAutoScroll,
              let currentTabID,
              pendingBottomScrollOutcome?.tabID == currentTabID,
              !isUserInteractingWithScroll
        else {
            return false
        }
        switch source {
        case .explicitBottomAction:
            return !isInteractionBlockerVisible && !isRehydrateRestoreActive
        case .pinnedFollowMaintenance:
            return isPinnedToLiveBottom
                && !userDetachedAutoFollow
                && !isInteractionBlockerVisible
                && !isRehydrateRestoreActive
        }
    }

    func bottomScrollOutcomeSource(for reason: AgentTranscriptScrollReason) -> AgentTranscriptBottomScrollOutcomeSource? {
        switch reason {
        case .bottomButtonTap:
            .explicitBottomAction
        case .transcriptChangeWhilePinned,
             .waitingStateChange,
             .busyStateChange,
             .bottomClearanceChange,
             .nearBottomReengaged,
             .userSendWhilePinned,
             .userSendWhileDetached:
            .pinnedFollowMaintenance
        default:
            nil
        }
    }

    func recordPendingBottomScrollOutcomeLayoutMutationIfNeeded(
        oldMetrics: AgentTranscriptScrollMetrics,
        newMetrics: AgentTranscriptScrollMetrics
    ) {
        guard let pendingBottomScrollOutcome,
              pendingBottomScrollOutcome.didExecute
        else {
            return
        }
        guard AgentTranscriptBottomScrollOutcomeLayoutPolicy.hasMaterialLayoutMutation(
            oldMetrics: oldMetrics,
            newMetrics: newMetrics,
            contentHeightThreshold: Self.bottomScrollOutcomeContentHeightMutationThreshold,
            viewportHeightThreshold: Self.bottomScrollOutcomeViewportHeightMutationThreshold
        ) else {
            return
        }
        pendingBottomScrollOutcomeLastLayoutMutationAt = Date()
    }

    func scheduleDeferredPendingBottomScrollOutcomeResolve(
        for settleReason: AgentTranscriptScrollReason,
        after delay: TimeInterval
    ) {
        deferredPendingBottomScrollOutcomeTask?.cancel()
        let generationToken = pendingBottomScrollOutcomeGenerationToken
        deferredPendingBottomScrollOutcomeTask = Task { @MainActor in
            let nanoseconds = UInt64(max(0, delay) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled,
                  generationToken == pendingBottomScrollOutcomeGenerationToken
            else {
                return
            }
            deferredPendingBottomScrollOutcomeTask = nil
            resolvePendingBottomScrollOutcomeOnSettled(for: settleReason)
        }
    }

    func cancelPendingBottomScrollOutcome(
        reason: String,
        matchingSource: AgentTranscriptBottomScrollOutcomeSource? = nil,
        onlyIfUnexecuted: Bool = false
    ) {
        guard let pendingBottomScrollOutcome else { return }
        if let matchingSource, pendingBottomScrollOutcome.source != matchingSource {
            return
        }
        if onlyIfUnexecuted, pendingBottomScrollOutcome.didExecute {
            return
        }
        bottomScrollOutcome.reset()
        #if DEBUG
            debugConsoleLog(
                "bottomScrollOutcome canceled",
                details: "reason=\(reason) source=\(pendingBottomScrollOutcome.source) executed=\(pendingBottomScrollOutcome.didExecute)"
            )
            if isStressHarnessEnabled, pendingBottomScrollOutcome.source == .explicitBottomAction {
                stressTelemetryState.lastScrollToBottomOutcome = "canceled"
                publishStressTelemetrySnapshot()
            }
        #endif
    }

    func cancelPendingBottomScrollOutcomeIfUnexecuted(reason: String = "cancelUnexecutedPendingBottomOutcome") {
        cancelPendingBottomScrollOutcome(reason: reason, onlyIfUnexecuted: true)
    }

    func cancelInvalidPendingBottomScrollOutcome(reason: String) {
        guard let pendingBottomScrollOutcome else { return }
        guard !isBottomScrollOutcomeContextValid(pendingBottomScrollOutcome.source) else { return }
        cancelPendingBottomScrollOutcome(reason: reason)
    }

    var hasPendingExplicitBottomScrollOutcome: Bool {
        guard let pendingBottomScrollOutcome,
              pendingBottomScrollOutcome.tabID == currentTabID
        else {
            return false
        }
        return pendingBottomScrollOutcome.source == .explicitBottomAction
    }

    func shouldSuppressPinnedMaintenanceWhileExplicitBottomOutcomePending(
        source: PinnedBottomRequestSource
    ) -> Bool {
        guard hasPendingExplicitBottomScrollOutcome else { return false }
        switch source {
        case .transcriptChangeWhilePinned, .waitingStateChange, .busyStateChange, .bottomClearanceChange:
            return true
        case .smoothSend:
            return false
        }
    }

    func shouldAbortCompetingPinnedMaintenanceDuringExplicitBottomOutcome(
        _ reason: AgentTranscriptScrollReason
    ) -> Bool {
        hasPendingExplicitBottomScrollOutcome && isPinnedMaintenanceReason(reason)
    }

    func beginPendingBottomScrollOutcomeIfNeeded(for reason: AgentTranscriptScrollReason) {
        guard let source = bottomScrollOutcomeSource(for: reason),
              supportsAutoScroll,
              let currentTabID,
              isCurrentTranscriptPresentationHydrated
        else {
            return
        }
        if source == .pinnedFollowMaintenance, hasPendingExplicitBottomScrollOutcome {
            return
        }
        if let pendingBottomScrollOutcome,
           pendingBottomScrollOutcome.tabID == currentTabID,
           pendingBottomScrollOutcome.source == source,
           !pendingBottomScrollOutcome.didExecute
        {
            return
        }

        bottomScrollOutcome.prepareForNewPendingOutcome()
        pendingBottomScrollOutcome = PendingBottomScrollOutcome(
            tabID: currentTabID,
            startedAt: Date(),
            baselineDistanceToBottom: scrollMetrics.distanceToBottom,
            source: source
        )
        cancelDetachedPresentationRevisionCheck()
        #if DEBUG
            debugConsoleLog(
                "bottomScrollOutcome began",
                details: "source=\(source) distance=\(Int(scrollMetrics.distanceToBottom)) reason=\(reason)"
            )
            if isStressHarnessEnabled {
                if source == .explicitBottomAction {
                    stressTelemetryState.scrollToBottomTapCount += 1
                }
                stressTelemetryState.lastScrollToBottomOutcome = "pending"
                noteStressHarness(
                    "Bottom scroll outcome began: source=\(source) distance=\(Int(scrollMetrics.distanceToBottom)) reason=\(reason)"
                )
                publishStressTelemetrySnapshot()
            }
        #endif
    }

    func markPendingBottomScrollOutcomeExecutedIfNeeded(for reason: AgentTranscriptScrollReason) -> Bool {
        guard var pendingBottomScrollOutcome,
              pendingBottomScrollOutcome.tabID == currentTabID
        else {
            return false
        }
        switch (pendingBottomScrollOutcome.source, reason) {
        case (.explicitBottomAction, .bottomButtonTap):
            pendingBottomScrollOutcome.didExecute = true
            self.pendingBottomScrollOutcome = pendingBottomScrollOutcome
            return true
        case (.pinnedFollowMaintenance, _) where isPinnedMaintenanceReason(reason):
            pendingBottomScrollOutcome.didExecute = true
            self.pendingBottomScrollOutcome = pendingBottomScrollOutcome
            return true
        default:
            return false
        }
    }

    func resolvePendingBottomScrollOutcomeOnSettled(for settleReason: AgentTranscriptScrollReason) {
        guard let pendingBottomScrollOutcome,
              currentTabID == pendingBottomScrollOutcome.tabID
        else {
            return
        }
        guard isBottomScrollOutcomeContextValid(pendingBottomScrollOutcome.source) else {
            cancelPendingBottomScrollOutcome(reason: "invalidSettledContext")
            return
        }
        let now = Date()
        if pendingBottomScrollOutcome.didExecute,
           now.timeIntervalSince(pendingBottomScrollOutcome.startedAt) < Self.bottomScrollOutcomeMaxPendingAge,
           let quietDelay = AgentTranscriptBottomScrollOutcomeLayoutPolicy.remainingQuietDelay(
               lastLayoutMutationAt: pendingBottomScrollOutcomeLastLayoutMutationAt,
               now: now,
               quietPeriod: Self.bottomScrollOutcomeLayoutQuietPeriod
           )
        {
            scheduleDeferredPendingBottomScrollOutcomeResolve(for: settleReason, after: quietDelay)
            return
        }
        deferredPendingBottomScrollOutcomeTask?.cancel()
        deferredPendingBottomScrollOutcomeTask = nil

        let reachedBottom = isNearBottom || scrollMetrics.distanceToBottom <= Self.scrollToBottomSuccessDistanceThreshold
        let outcome: String
        if pendingBottomScrollOutcome.didExecute, reachedBottom {
            outcome = "reachedBottom"
            bottomScrollOutcome.reset()
        } else if pendingBottomScrollOutcome.didExecute {
            outcome = "noEffect"
            bottomScrollOutcome.reset()
        } else {
            outcome = "canceled"
            bottomScrollOutcome.reset()
        }

        #if DEBUG
            debugConsoleLog(
                "bottomScrollOutcome settled",
                details: "source=\(pendingBottomScrollOutcome.source) settleReason=\(settleReason) outcome=\(outcome) baselineDistance=\(Int(pendingBottomScrollOutcome.baselineDistanceToBottom)) finalDistance=\(Int(scrollMetrics.distanceToBottom))"
            )
            if isStressHarnessEnabled {
                if pendingBottomScrollOutcome.source == .explicitBottomAction {
                    switch outcome {
                    case "reachedBottom":
                        stressTelemetryState.scrollToBottomSuccessCount += 1
                    case "noEffect":
                        stressTelemetryState.scrollToBottomNoEffectCount += 1
                    default:
                        break
                    }
                }
                stressTelemetryState.lastScrollToBottomOutcome = outcome
                noteStressHarness(
                    "Bottom scroll outcome settled: source=\(pendingBottomScrollOutcome.source) settleReason=\(settleReason) outcome=\(outcome) baselineDistance=\(Int(pendingBottomScrollOutcome.baselineDistanceToBottom)) finalDistance=\(Int(scrollMetrics.distanceToBottom))"
                )
                publishStressTelemetrySnapshot()
            }
        #endif
    }

    #if DEBUG
        func recordPinnedHistoricalExposureIfNeeded(jumpDelta: CGFloat, newMetrics: AgentTranscriptScrollMetrics) {
            guard let threshold = stressHarnessCatastrophicHistoricalExposureBlockThreshold,
                  threshold > 0,
                  isPinnedToLiveBottom,
                  !userDetachedAutoFollow,
                  !programmaticScrollGate.isInFlight,
                  !isUserInteractingWithScroll,
                  !isInteractionBlockerVisible,
                  !isRehydrateRestoreActive,
                  newMetrics.distanceToBottom > Self.scrollButtonVisibilityThreshold || jumpDelta > Self.scrollButtonVisibilityThreshold
            else {
                stressTelemetryState.wasTrackingHistoricalExposure = false
                stressTelemetryState.wasTrackingLargeStreamingHistoricalExposure = false
                return
            }

            let now = Date()
            if isLargeStressStreamingAssistantActive {
                stressTelemetryState.lastLargeStreamingAssistantActiveAt = now
            }
            let catastrophicJumpThreshold = stressHarnessCatastrophicJumpThresholdPoints ?? 0
            let tracksLargeStreamingExposure = isLargeStressStreamingContextActive(now: now)

            // The transcript does not track a top-visible block while pinned, so exposure is
            // inferred from viewport geometry alone.
            let unanchoredExposureTriggered = canScrollTowardHistory
                && catastrophicJumpThreshold > 0
                && (jumpDelta >= catastrophicJumpThreshold || newMetrics.distanceToBottom >= catastrophicJumpThreshold)
                && visibleTranscriptBlocks.count > threshold
            guard unanchoredExposureTriggered else {
                stressTelemetryState.wasTrackingHistoricalExposure = false
                stressTelemetryState.wasTrackingLargeStreamingHistoricalExposure = false
                return
            }
            let blockID: String? = nil
            let kind = "unanchoredViewport"
            let blocksBelowTop = max(threshold, visibleTranscriptBlocks.count - 1)
            stressTelemetryState.maxUnexpectedHistoricalExposureBlocksBelowTop = max(
                stressTelemetryState.maxUnexpectedHistoricalExposureBlocksBelowTop,
                blocksBelowTop
            )
            stressTelemetryState.lastUnexpectedHistoricalExposureBlockID = blockID
            stressTelemetryState.lastUnexpectedHistoricalExposureKind = kind
            if !stressTelemetryState.wasTrackingHistoricalExposure {
                stressTelemetryState.unexpectedHistoricalExposureCount += 1
                noteStressHarness(
                    "Unexpected historical exposure while pinned: topBlock=\(blockID ?? "nil") kind=\(kind) blocksBelowTop=\(blocksBelowTop) distance=\(Int(newMetrics.distanceToBottom)) jumpDelta=\(Int(jumpDelta))"
                )
            }
            stressTelemetryState.wasTrackingHistoricalExposure = true

            if tracksLargeStreamingExposure {
                stressTelemetryState.maxLargeStreamingHistoricalExposureBlocksBelowTop = max(
                    stressTelemetryState.maxLargeStreamingHistoricalExposureBlocksBelowTop,
                    blocksBelowTop
                )
                stressTelemetryState.lastLargeStreamingHistoricalExposureBlockID = blockID
                stressTelemetryState.lastLargeStreamingHistoricalExposureKind = kind
                if !stressTelemetryState.wasTrackingLargeStreamingHistoricalExposure {
                    stressTelemetryState.largeStreamingHistoricalExposureCount += 1
                    noteStressHarness(
                        "Large streaming markdown historical exposure recorded: topBlock=\(blockID ?? "nil") kind=\(kind) blocksBelowTop=\(blocksBelowTop) distance=\(Int(newMetrics.distanceToBottom)) jumpDelta=\(Int(jumpDelta)) chars=\(activeStressStreamingAssistantCharacterCount) lines=\(activeStressStreamingAssistantLineCount)"
                    )
                }
                stressTelemetryState.wasTrackingLargeStreamingHistoricalExposure = true
            } else {
                stressTelemetryState.wasTrackingLargeStreamingHistoricalExposure = false
            }
        }
    #else
        func recordPinnedHistoricalExposureIfNeeded(jumpDelta: CGFloat, newMetrics: AgentTranscriptScrollMetrics) {}
    #endif

    func recordScrollGeometryTransition(
        proxy: ScrollViewProxy,
        oldMetrics: AgentTranscriptScrollMetrics,
        newMetrics: AgentTranscriptScrollMetrics
    ) {
        #if DEBUG
            guard isStressHarnessEnabled else {
                completeSmoothPinnedSendIfNeeded()
                return
            }
            let now = Date()
            if isLargeStressStreamingAssistantActive {
                stressTelemetryState.lastLargeStreamingAssistantActiveAt = now
            }
            let previousDistance = lastTelemetryDistanceToBottom ?? oldMetrics.distanceToBottom
            let delta = abs(newMetrics.distanceToBottom - previousDistance)
            let jumpThreshold: CGFloat = 60
            let pinnedJumpTelemetrySuppressedUntil = scrollEngine.rehydrate.pinnedJumpTelemetrySuppressedUntil
            let pinnedJumpTelemetrySuppressed = isRehydrateRestoreActive || (pinnedJumpTelemetrySuppressedUntil.map { now < $0 } ?? false)
            if !programmaticScrollGate.isInFlight,
               !isUserInteractingWithScroll,
               !isInteractionBlockerVisible,
               !pinnedJumpTelemetrySuppressed
            {
                let driftTriggered = isPinnedToLiveBottom && newMetrics.distanceToBottom > Self.scrollButtonVisibilityThreshold
                if driftTriggered {
                    stressTelemetryState.maxUnexpectedPinnedDrift = max(
                        stressTelemetryState.maxUnexpectedPinnedDrift,
                        newMetrics.distanceToBottom
                    )
                    if !stressTelemetryState.wasTrackingPinnedDrift {
                        stressTelemetryState.unexpectedPinnedDriftCount += 1
                    }
                }
                stressTelemetryState.wasTrackingPinnedDrift = driftTriggered
                let jumpTriggered = isPinnedToLiveBottom && delta > jumpThreshold
                if jumpTriggered {
                    stressTelemetryState.maxUnexpectedJumpMagnitude = max(
                        stressTelemetryState.maxUnexpectedJumpMagnitude,
                        delta
                    )
                    if !stressTelemetryState.wasTrackingJump {
                        stressTelemetryState.unexpectedJumpCount += 1
                        if isStressHarnessEnabled {
                            noteStressHarness(
                                "Unexpected pinned jump recorded: delta=\(Int(delta)) old=\(Int(previousDistance)) new=\(Int(newMetrics.distanceToBottom)) reason=\(stressTelemetryState.lastScrollIntentReason ?? "nil")"
                            )
                        }
                    }
                    let tracksLargeStreamingJump = isLargeStressStreamingContextActive(now: now)
                    if tracksLargeStreamingJump {
                        stressTelemetryState.maxLargeStreamingPinnedJumpMagnitude = max(
                            stressTelemetryState.maxLargeStreamingPinnedJumpMagnitude,
                            delta
                        )
                        if !stressTelemetryState.wasTrackingLargeStreamingJump {
                            stressTelemetryState.largeStreamingPinnedJumpCount += 1
                        }
                    }
                    if let threshold = stressHarnessCatastrophicJumpThresholdPoints,
                       delta >= threshold
                    {
                        let lastReason = stressTelemetryState.lastScrollIntentReason ?? "nil"
                        let lastSettledReason = stressTelemetryState.lastSettledBottomReason ?? "nil"
                        let pendingSource = pendingPinnedBottomSource.map(String.init(describing:)) ?? "nil"
                        let deferredSource = deferredPinnedCorrectionAfterSmoothSend.map(String.init(describing:)) ?? "nil"
                        let msSinceLastBottomSettle = lastBottomSettleAt.map { max(0, Date().timeIntervalSince($0) * 1000) } ?? -1
                        noteStressHarness(
                            "Catastrophic pinned jump recorded: delta=\(Int(delta)) old=\(Int(previousDistance)) new=\(Int(newMetrics.distanceToBottom)) reason=\(lastReason) lastSettled=\(lastSettledReason) pendingSource=\(pendingSource) deferredSource=\(deferredSource) msSinceSettle=\(Int(msSinceLastBottomSettle)) pinned=\(isPinnedToLiveBottom) inFlight=\(programmaticScrollGate.isInFlight)"
                        )
                        if tracksLargeStreamingJump, !stressTelemetryState.wasTrackingLargeStreamingJump {
                            noteStressHarness(
                                "Large streaming markdown pinned jump recorded: delta=\(Int(delta)) old=\(Int(previousDistance)) new=\(Int(newMetrics.distanceToBottom)) chars=\(activeStressStreamingAssistantCharacterCount) lines=\(activeStressStreamingAssistantLineCount) reason=\(lastReason) lastSettled=\(lastSettledReason) pendingSource=\(pendingSource) deferredSource=\(deferredSource) msSinceSettle=\(Int(msSinceLastBottomSettle))"
                            )
                        }
                    }
                    stressTelemetryState.wasTrackingLargeStreamingJump = tracksLargeStreamingJump
                } else {
                    stressTelemetryState.wasTrackingLargeStreamingJump = false
                }
                stressTelemetryState.wasTrackingJump = jumpTriggered
                recordPinnedHistoricalExposureIfNeeded(jumpDelta: delta, newMetrics: newMetrics)
            } else {
                stressTelemetryState.wasTrackingPinnedDrift = false
                stressTelemetryState.wasTrackingJump = false
                stressTelemetryState.wasTrackingHistoricalExposure = false
                stressTelemetryState.wasTrackingLargeStreamingJump = false
                stressTelemetryState.wasTrackingLargeStreamingHistoricalExposure = false
            }
            let detachedJumpTriggered = userDetachedAutoFollow
                && !isPinnedToLiveBottom
                && !isUserInteractingWithScroll
                && !isInteractionBlockerVisible
                && !isRehydrateRestoreActive
                && delta > jumpThreshold
            if detachedJumpTriggered {
                stressTelemetryState.maxDetachedJumpMagnitude = max(
                    stressTelemetryState.maxDetachedJumpMagnitude,
                    delta
                )
                if !stressTelemetryState.wasTrackingDetachedJump {
                    stressTelemetryState.detachedJumpCount += 1
                }
            }
            stressTelemetryState.wasTrackingDetachedJump = detachedJumpTriggered
            lastTelemetryDistanceToBottom = newMetrics.distanceToBottom
        #endif
        completeSmoothPinnedSendIfNeeded()
        publishStressTelemetrySnapshot()
    }

    func publishStressTelemetrySnapshot() {
        #if DEBUG
            guard let stressHarness else { return }
            let visibleRenderStates = Array(visibleToolCardRenderStatesByID.values)
            let expandedApplyEditsCardCount = visibleRenderStates.count(where: { $0.toolName == "apply_edits" && $0.isExpanded })
            let expandedApplyEditsDiffPreviewCardCount = visibleRenderStates.count(where: {
                $0.toolName == "apply_edits" && $0.isExpanded && $0.renderMode == .diffPreview
            })
            let expandedApplyEditsMarkdownFallbackCardCount = visibleRenderStates.count(where: {
                $0.toolName == "apply_edits" && $0.isExpanded && $0.renderMode == .markdownFallback
            })
            let expandedApplyPatchCardCount = visibleRenderStates.count(where: { $0.toolName == "apply_patch" && $0.isExpanded })
            let expandedApplyPatchDiffPreviewCardCount = visibleRenderStates.count(where: {
                $0.toolName == "apply_patch" && $0.isExpanded && $0.renderMode == .diffPreview
            })
            let expandedApplyPatchMarkdownFallbackCardCount = visibleRenderStates.count(where: {
                $0.toolName == "apply_patch" && $0.isExpanded && $0.renderMode == .markdownFallback
            })
            let liveBashCardCount = visibleRenderStates.count(where: { $0.toolName == "bash" && $0.bashPhase == .live })
            let expandedLiveBashCardCount = visibleRenderStates.count(where: { $0.toolName == "bash" && $0.bashPhase == .live && $0.isExpanded })
            let completedBashCardCount = visibleRenderStates.count(where: { $0.toolName == "bash" && $0.bashPhase == .completed })
            let expandedCompletedBashCardCount = visibleRenderStates.count(where: { $0.toolName == "bash" && $0.bashPhase == .completed && $0.isExpanded })
            let latestExpandedHighSignalState = visibleRenderStates
                .filter { $0.isExpanded && ($0.toolName == "apply_edits" || $0.toolName == "apply_patch" || $0.toolName == "bash") }
                .sorted { lhs, rhs in lhs.itemID.uuidString < rhs.itemID.uuidString }
                .last
            let latestExpandedHighSignalToolDescription = latestExpandedHighSignalState.map { state in
                if state.toolName == "bash", let bashPhase = state.bashPhase {
                    return "bash-\(bashPhase.rawValue):\(debugShortID(state.itemID))"
                }
                return "\(state.toolName):\(debugShortID(state.itemID))"
            }
            let latestExpandedHighSignalRenderMode = latestExpandedHighSignalState?.renderMode?.rawValue
            let storedDetachedTargetDescription: String? = nil
            let storedDetachedAnchorDescription: String? = nil
            if isLargeStressStreamingAssistantActive {
                stressTelemetryState.lastLargeStreamingAssistantActiveAt = Date()
            }
            let readingContext = stressReadingContext
            stressHarness.readingProbe?.refreshAnchor(context: readingContext)
            let readingTracker = stressHarness.readingProbe?.tracker
            stressHarness.frameIntervalSampler.setCollecting(activeStressStreamingAssistantItem != nil)
            let frameIntervalSummary = stressHarness.frameIntervalSampler.currentSummary()
            let activeStreamingAssistantCharacterCount = activeStressStreamingAssistantCharacterCount
            let activeStreamingAssistantLineCount = activeStressStreamingAssistantLineCount
            let isLargeStreamingAssistantActive = isLargeStressStreamingAssistantActive
            stressTelemetryState.sampleIndex += 1
            stressHarness.recordScrollSnapshot(
                .init(
                    sampleIndex: stressTelemetryState.sampleIndex,
                    timestamp: Date(),
                    tabID: currentTabID,
                    isPinnedToLiveBottom: isPinnedToLiveBottom,
                    userDetachedAutoFollow: userDetachedAutoFollow,
                    canScrollTowardHistory: canScrollTowardHistory,
                    canScrollTowardLiveBottom: canScrollTowardLiveBottom,
                    isNearBottom: isNearBottom,
                    distanceToBottom: scrollMetrics.distanceToBottom,
                    readingAnchorBlockID: readingContext.isDetachedReading ? readingTracker?.anchorBlockID : nil,
                    lastScrollIntentReason: stressTelemetryState.lastScrollIntentReason,
                    lastSettledBottomReason: stressTelemetryState.lastSettledBottomReason,
                    pendingPinnedBottomSourceDescription: pendingPinnedBottomSource.map(String.init(describing:)),
                    hasPendingPinnedBottomFlush: pendingPinnedBottomSource != nil,
                    deferredPinnedCorrectionSourceDescription: deferredPinnedCorrectionAfterSmoothSend.map(String.init(describing:)),
                    millisecondsSinceLastBottomSettle: lastBottomSettleAt.map { max(0, Date().timeIntervalSince($0) * 1000) },
                    scrollIntentCount: stressTelemetryState.scrollIntentCount,
                    detachCount: stressTelemetryState.detachCount,
                    repinCount: stressTelemetryState.repinCount,
                    unexpectedPinnedDriftCount: stressTelemetryState.unexpectedPinnedDriftCount,
                    maxUnexpectedPinnedDrift: stressTelemetryState.maxUnexpectedPinnedDrift,
                    unexpectedJumpCount: stressTelemetryState.unexpectedJumpCount,
                    maxUnexpectedJumpMagnitude: stressTelemetryState.maxUnexpectedJumpMagnitude,
                    unexpectedHistoricalExposureCount: stressTelemetryState.unexpectedHistoricalExposureCount,
                    maxUnexpectedHistoricalExposureBlocksBelowTop: stressTelemetryState.maxUnexpectedHistoricalExposureBlocksBelowTop,
                    lastUnexpectedHistoricalExposureBlockID: stressTelemetryState.lastUnexpectedHistoricalExposureBlockID,
                    lastUnexpectedHistoricalExposureKind: stressTelemetryState.lastUnexpectedHistoricalExposureKind,
                    activeStreamingAssistantCharacterCount: activeStreamingAssistantCharacterCount,
                    activeStreamingAssistantLineCount: activeStreamingAssistantLineCount,
                    isLargeStreamingAssistantActive: isLargeStreamingAssistantActive,
                    largeStreamingPinnedJumpCount: stressTelemetryState.largeStreamingPinnedJumpCount,
                    maxLargeStreamingPinnedJumpMagnitude: stressTelemetryState.maxLargeStreamingPinnedJumpMagnitude,
                    largeStreamingHistoricalExposureCount: stressTelemetryState.largeStreamingHistoricalExposureCount,
                    maxLargeStreamingHistoricalExposureBlocksBelowTop: stressTelemetryState.maxLargeStreamingHistoricalExposureBlocksBelowTop,
                    lastLargeStreamingHistoricalExposureBlockID: stressTelemetryState.lastLargeStreamingHistoricalExposureBlockID,
                    lastLargeStreamingHistoricalExposureKind: stressTelemetryState.lastLargeStreamingHistoricalExposureKind,
                    detachedJumpCount: stressTelemetryState.detachedJumpCount,
                    maxDetachedJumpMagnitude: stressTelemetryState.maxDetachedJumpMagnitude,
                    positionShiftWhileReadingCount: readingTracker?.positionShiftWhileReadingCount ?? 0,
                    maxPositionShiftWhileReading: readingTracker?.maxPositionShiftWhileReading ?? 0,
                    snapBackWhileReadingCount: stressTelemetryState.snapBackWhileReadingCount,
                    streamingFrameIntervalSampleCount: frameIntervalSummary?.sampleCount ?? 0,
                    streamingFrameIntervalP50MS: frameIntervalSummary?.p50MS,
                    streamingFrameIntervalP95MS: frameIntervalSummary?.p95MS,
                    streamingFrameIntervalP99MS: frameIntervalSummary?.p99MS,
                    storedDetachedTargetDescription: storedDetachedTargetDescription,
                    storedDetachedAnchorDescription: storedDetachedAnchorDescription,
                    storedDetachedViewportMinY: nil,
                    detachedAcceptedDriftCount: stressTelemetryState.detachedAcceptedDriftCount,
                    detachedRestoreIntentCount: stressTelemetryState.detachedRestoreIntentCount,
                    lastDetachedRebaseAction: stressTelemetryState.lastDetachedRebaseAction,
                    smoothSendScrollCount: stressTelemetryState.smoothSendScrollCount,
                    smoothSendStartCount: stressTelemetryState.smoothSendStartCount,
                    smoothSendCompletionCount: stressTelemetryState.smoothSendCompletionCount,
                    smoothSendFinishedWithoutAnimationCount: stressTelemetryState.smoothSendFinishedWithoutAnimationCount,
                    smoothSendInterruptedCount: stressTelemetryState.smoothSendInterruptedCount,
                    smoothSendCorrectiveScrollCount: stressTelemetryState.smoothSendCorrectiveScrollCount,
                    lastSmoothSendSettleDurationMS: stressTelemetryState.lastSmoothSendSettleDurationMS,
                    maxSmoothSendSettleDurationMS: stressTelemetryState.maxSmoothSendSettleDurationMS,
                    projectionBuildCount: transcriptPresentation.performanceSnapshot.projectionBuildCount,
                    projectionPublishCount: transcriptPresentation.performanceSnapshot.projectionPublishCount,
                    lastProjectionBuildDurationMS: transcriptPresentation.performanceSnapshot.lastProjectionBuildDurationMS,
                    maxProjectionBuildDurationMS: transcriptPresentation.performanceSnapshot.maxProjectionBuildDurationMS,
                    lastColdLoadProjectionBuildDurationMS: transcriptPresentation.performanceSnapshot.lastColdLoadProjectionBuildDurationMS,
                    refreshRequestCount: transcriptPresentation.performanceSnapshot.refreshRequestCount,
                    refreshCoalescedCount: transcriptPresentation.performanceSnapshot.refreshCoalescedCount,
                    refreshImmediateCount: transcriptPresentation.performanceSnapshot.refreshImmediateCount,
                    lastRefreshTotalDurationMS: transcriptPresentation.performanceSnapshot.lastRefreshTotalDurationMS,
                    maxRefreshTotalDurationMS: transcriptPresentation.performanceSnapshot.maxRefreshTotalDurationMS,
                    lastImportDurationMS: transcriptPresentation.performanceSnapshot.lastImportDurationMS,
                    maxImportDurationMS: transcriptPresentation.performanceSnapshot.maxImportDurationMS,
                    incrementalImportAttemptCount: transcriptPresentation.performanceSnapshot.incrementalImportAttemptCount,
                    incrementalImportSuccessCount: transcriptPresentation.performanceSnapshot.incrementalImportSuccessCount,
                    incrementalImportFallbackCount: transcriptPresentation.performanceSnapshot.incrementalImportFallbackCount,
                    frontierReuseAttemptCount: transcriptPresentation.performanceSnapshot.frontierReuseAttemptCount,
                    frontierReuseSuccessCount: transcriptPresentation.performanceSnapshot.frontierReuseSuccessCount,
                    frontierReuseFallbackCount: transcriptPresentation.performanceSnapshot.frontierReuseFallbackCount,
                    lastIncrementalImportDurationMS: transcriptPresentation.performanceSnapshot.lastIncrementalImportDurationMS,
                    maxIncrementalImportDurationMS: transcriptPresentation.performanceSnapshot.maxIncrementalImportDurationMS,
                    lastPayloadCaptureDurationMS: transcriptPresentation.performanceSnapshot.lastPayloadCaptureDurationMS,
                    maxPayloadCaptureDurationMS: transcriptPresentation.performanceSnapshot.maxPayloadCaptureDurationMS,
                    lastSanitizeDurationMS: transcriptPresentation.performanceSnapshot.lastSanitizeDurationMS,
                    maxSanitizeDurationMS: transcriptPresentation.performanceSnapshot.maxSanitizeDurationMS,
                    sanitizeReuseAttemptCount: transcriptPresentation.performanceSnapshot.sanitizeReuseAttemptCount,
                    sanitizeReuseSuccessCount: transcriptPresentation.performanceSnapshot.sanitizeReuseSuccessCount,
                    sanitizeReuseFallbackCount: transcriptPresentation.performanceSnapshot.sanitizeReuseFallbackCount,
                    projectionReuseAttemptCount: transcriptPresentation.performanceSnapshot.projectionReuseAttemptCount,
                    projectionReuseSuccessCount: transcriptPresentation.performanceSnapshot.projectionReuseSuccessCount,
                    projectionReuseFallbackCount: transcriptPresentation.performanceSnapshot.projectionReuseFallbackCount,
                    lastSourceItemCount: transcriptPresentation.performanceSnapshot.lastSourceItemCount,
                    lastPayloadCaptureScannedItemCount: transcriptPresentation.performanceSnapshot.lastPayloadCaptureScannedItemCount,
                    lastSanitizedActivityCount: transcriptPresentation.performanceSnapshot.lastSanitizedActivityCount,
                    lastSanitizeReusedTurnCount: transcriptPresentation.performanceSnapshot.lastSanitizeReusedTurnCount,
                    lastProjectionReusedTurnCount: transcriptPresentation.performanceSnapshot.lastProjectionReusedTurnCount,
                    retainedRawPayloadEntryCount: transcriptPresentation.performanceSnapshot.retainedRawPayloadEntryCount,
                    retainedRawPayloadTotalBytes: transcriptPresentation.performanceSnapshot.retainedRawPayloadTotalBytes,
                    coldRestoreStartCount: stressTelemetryState.coldRestoreStartCount,
                    coldRestoreScrollCount: stressTelemetryState.coldRestoreScrollCount,
                    coldRestoreCorrectiveScrollCount: stressTelemetryState.coldRestoreCorrectiveScrollCount,
                    coldRestoreCompletionCount: stressTelemetryState.coldRestoreCompletionCount,
                    lastColdRestoreSettleDurationMS: stressTelemetryState.lastColdRestoreSettleDurationMS,
                    maxColdRestoreSettleDurationMS: stressTelemetryState.maxColdRestoreSettleDurationMS,
                    manualScrollGestureCount: stressTelemetryState.manualScrollGestureCount,
                    manualScrollEffectCount: stressTelemetryState.manualScrollEffectCount,
                    manualScrollTowardHistoryGestureCount: stressTelemetryState.manualScrollTowardHistoryGestureCount,
                    manualScrollTowardHistoryEffectCount: stressTelemetryState.manualScrollTowardHistoryEffectCount,
                    manualScrollTowardLiveBottomGestureCount: stressTelemetryState.manualScrollTowardLiveBottomGestureCount,
                    manualScrollTowardLiveBottomEffectCount: stressTelemetryState.manualScrollTowardLiveBottomEffectCount,
                    manualScrollUnknownDirectionCount: stressTelemetryState.manualScrollUnknownDirectionCount,
                    lastManualScrollDirection: stressTelemetryState.lastManualScrollDirection,
                    lastManualScrollOutcome: stressTelemetryState.lastManualScrollOutcome,
                    scrollToBottomTapCount: stressTelemetryState.scrollToBottomTapCount,
                    scrollToBottomSuccessCount: stressTelemetryState.scrollToBottomSuccessCount,
                    scrollToBottomNoEffectCount: stressTelemetryState.scrollToBottomNoEffectCount,
                    lastScrollToBottomOutcome: stressTelemetryState.lastScrollToBottomOutcome,
                    expandedApplyEditsCardCount: expandedApplyEditsCardCount,
                    expandedApplyEditsDiffPreviewCardCount: expandedApplyEditsDiffPreviewCardCount,
                    expandedApplyEditsMarkdownFallbackCardCount: expandedApplyEditsMarkdownFallbackCardCount,
                    expandedApplyPatchCardCount: expandedApplyPatchCardCount,
                    expandedApplyPatchDiffPreviewCardCount: expandedApplyPatchDiffPreviewCardCount,
                    expandedApplyPatchMarkdownFallbackCardCount: expandedApplyPatchMarkdownFallbackCardCount,
                    liveBashCardCount: liveBashCardCount,
                    expandedLiveBashCardCount: expandedLiveBashCardCount,
                    completedBashCardCount: completedBashCardCount,
                    expandedCompletedBashCardCount: expandedCompletedBashCardCount,
                    latestExpandedHighSignalToolDescription: latestExpandedHighSignalToolDescription,
                    latestExpandedHighSignalRenderMode: latestExpandedHighSignalRenderMode,
                    supportsGeometryMetrics: supportsAutoScroll
                )
            )
        #endif
    }

    func visibleStandaloneToolName(for block: AgentTranscriptRenderBlock) -> String? {
        guard block.kind == .standaloneTool else { return nil }
        for row in block.rows.reversed() {
            guard let normalizedToolName = normalizedToolCardName(row.toolName) else { continue }
            return normalizedToolName
        }
        return nil
    }

    func publishGroupingSnapshot() {
        #if DEBUG
            guard let stressHarness else { return }
            let latestCluster = visibleTranscriptBlocks.last(where: { $0.kind == .activityCluster })
            let visibleStandaloneToolNameCounts = Dictionary(
                visibleTranscriptBlocks
                    .filter { $0.kind == .standaloneTool }
                    .compactMap { block in
                        visibleStandaloneToolName(for: block).map { ($0, 1) }
                    },
                uniquingKeysWith: +
            )
            let latestVisibleTurnID = visibleTranscriptBlocks.last?.turnID
            let latestVisibleStandaloneToolNames = visibleTranscriptBlocks
                .filter { $0.kind == .standaloneTool && $0.turnID == latestVisibleTurnID }
                .compactMap(visibleStandaloneToolName(for:))
            let latestGroupedHistory = visibleTranscriptBlocks.last(where: { $0.kind == .groupedHistory })
            let toolGroups =
                latestGroupedHistory?.groupedHistory?.summary.toolSummary?.toolGroups
                    ?? latestCluster?.clusterSummary?.toolGroups
                    ?? []
            let archivedBlocks = transcriptSnapshot.archivedBlocks
            let groupingSampleIndex = max(1, stressTelemetryState.sampleIndex)
            stressHarness.recordGroupingSnapshot(
                .init(
                    sampleIndex: groupingSampleIndex,
                    visibleBlockKindCounts: Dictionary(visibleTranscriptBlocks.map { ($0.kind.rawValue, 1) }, uniquingKeysWith: +),
                    workingBlockKindCounts: Dictionary(transcriptPresentation.workingBlocks.map { ($0.kind.rawValue, 1) }, uniquingKeysWith: +),
                    archivedBlockKindCounts: Dictionary(archivedBlocks.map { ($0.kind.rawValue, 1) }, uniquingKeysWith: +),
                    visibleStandaloneToolNameCounts: visibleStandaloneToolNameCounts,
                    latestVisibleStandaloneToolNames: latestVisibleStandaloneToolNames,
                    latestClusterTitle: latestCluster.map { clusterSummaryTitle(for: $0) },
                    latestGroupedHistoryTitle: latestGroupedHistory.map { groupedSummaryTitle(summary: $0.groupedHistory?.summary) },
                    latestToolGroupLabels: toolGroups.map(\.label)
                )
            )
        #endif
    }

    var primaryEmptyStateWorkflows: [AgentEmptyStateWorkflowItem] {
        workflowStore.featuredWorkflows.filter { agentModeVM.effectiveWorkflowAvailability(for: $0) == .available }.map { workflow in
            AgentEmptyStateWorkflowItem(
                definition: workflow,
                description: emptyStateDescription(for: workflow)
            )
        }
    }

    /// All available workflows for the empty state, featured first then remaining.
    var allEmptyStateWorkflows: [AgentEmptyStateWorkflowItem] {
        let featured = workflowStore.featuredWorkflows
        let featuredIDs = Set(featured.map(\.id))
        let remaining = workflowStore.allWorkflows.filter { !featuredIDs.contains($0.id) }
        return (featured + remaining).filter { agentModeVM.effectiveWorkflowAvailability(for: $0) == .available }.map { workflow in
            AgentEmptyStateWorkflowItem(
                definition: workflow,
                description: emptyStateDescription(for: workflow)
            )
        }
    }

    var emptyStateTips: [AgentTipItem] {
        [
            AgentTipItem(
                icon: "bolt.fill",
                iconColor: .blue,
                title: "Use workflows to structure the next step",
                description: "Choose one before you send your message to get a more focused, multi-step result."
            ),
            AgentTipItem(
                icon: "bubble.left.and.text.bubble.right",
                iconColor: .purple,
                title: "\"Ask the oracle\" for a second opinion",
                description: "Tell the agent to ask the oracle when you want a plan, review, or fresh perspective from a separate model."
            ),
            AgentTipItem(
                icon: "brain",
                iconColor: .green,
                title: "The oracle follows the agent's reading context",
                description: "Files the agent reads are auto-selected, so the oracle stays up to date when you ask for a review or plan."
            ),
            AgentTipItem(
                icon: "person.2.fill",
                iconColor: .orange,
                title: "Delegate work with sub-agents",
                description: "Say \"use explore agent\" to research the codebase, or \"use engineer agent\" to build out a concrete set of changes in a separate session."
            ),
            AgentTipItem(
                icon: "gearshape.fill",
                iconColor: .indigo,
                title: "Let the agent tweak app settings",
                description: "Ask for changes like \"change the oracle model\" or \"switch to dark mode\" — the agent can update RepoPrompt's settings without leaving the chat."
            )
        ]
    }

    var restoringPaneView: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text("Restoring conversation…")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 14, weight: .medium))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    func unavailablePaneView(
        reason: AgentTranscriptPanePresentation.UnavailableReason,
        retry: AgentTranscriptRetryTarget?
    ) -> some View {
        VStack(spacing: 10) {
            Text(reason.message)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 14, weight: .medium))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let retry {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { recoveryActions(reason: reason, retry: retry) }
                    VStack(spacing: 8) { recoveryActions(reason: reason, retry: retry) }
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    @ViewBuilder
    private func recoveryActions(
        reason: AgentTranscriptPanePresentation.UnavailableReason,
        retry: AgentTranscriptRetryTarget
    ) -> some View {
        Button("Retry Loading") {
            _ = agentModeVM.retryTranscriptRestoration(retry)
        }
        if reason == .missing, let tabID = retry.target.tabID, let session = agentModeVM.sessions[tabID] {
            Button("Close Tab…") { requestUnavailableTabRemoval(session, retry: retry) }
        }
        Button("New Session") {
            Task { await agentModeVM.openNewAgentComposer() }
        }
    }

    func workspaceActivationFailureView(owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner) -> some View {
        VStack(spacing: 10) {
            Text(AgentModeViewModel.workspaceActivationFailureMessage)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 14, weight: .medium))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Retry") {
                Task { await agentModeVM.retryWorkspaceActivation(owner) }
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    var emptyStateView: some View {
        VStack(spacing: 20) {
            HStack(spacing: 10) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(.secondary.opacity(0.55))
                Text("What are we building?")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 23, weight: .semibold))
                    .foregroundColor(.secondary.opacity(0.9))
            }

            VStack(spacing: 10) {
                AgentEmptyStateWorkflowsObserverView(
                    statusPillsUI: statusPillsUI,
                    currentTabID: currentTabID,
                    workflows: allEmptyStateWorkflows,
                    onSelect: { workflow, isAlreadySelected in
                        if isAlreadySelected {
                            agentModeVM.selectWorkflow(nil)
                        } else {
                            agentModeVM.selectWorkflow(workflow.definition)
                        }
                        isInputFocused = true
                    },
                    editAction: {
                        NotificationCenter.default.post(
                            name: .showAgentWorkflowPopover,
                            object: nil,
                            userInfo: ["windowID": windowID]
                        )
                    }
                )
            }
            .frame(maxWidth: 620)

            AgentRotatingTipsView(tips: emptyStateTips)
                .frame(maxWidth: 460)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    func emptyStateDescription(for workflow: AgentWorkflowDefinition) -> String {
        if let builtInWorkflow = workflow.builtInWorkflow {
            return builtInWorkflow.descriptionText
        }

        if let description = workflow.descriptionText, !description.isEmpty {
            return description
        }
        return "Use this workflow to structure your next message."
    }
}

@MainActor
private struct AgentEmptyStateWorkflowsObserverView: View {
    @ObservedObject var statusPillsUI: AgentStatusPillsUIStore
    let currentTabID: UUID?
    let workflows: [AgentEmptyStateWorkflowItem]
    let onSelect: (AgentEmptyStateWorkflowItem, Bool) -> Void
    let editAction: () -> Void

    private var selectedWorkflowID: String? {
        let snapshot = statusPillsUI.snapshot
        guard snapshot.currentTabID == currentTabID else { return nil }
        return snapshot.selectedWorkflow?.id
    }

    var body: some View {
        let selectedID = selectedWorkflowID
        AgentPaginatedWorkflowsView(
            workflows: workflows,
            selectedWorkflowID: selectedID,
            onSelect: { workflow in
                onSelect(workflow, selectedID == workflow.definition.id)
            },
            editAction: editAction
        )
    }
}
