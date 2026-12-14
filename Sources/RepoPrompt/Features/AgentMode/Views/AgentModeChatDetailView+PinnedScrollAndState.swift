import Combine
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext
import SwiftUI

extension AgentTranscriptRenderBlock {
    var supportsActivityExpansion: Bool {
        switch kind {
        case .activityCluster:
            !rows.isEmpty
        case .groupedHistory:
            !(groupedHistory?.sections.isEmpty ?? true)
        case .request, .collapsedHistoryRange, .standaloneAssistant, .standaloneTool, .standaloneNote, .middleSummary, .conclusion:
            false
        }
    }

    /// A deliberate collapse still owns its children. Only an inert header needs
    /// a separate message surface, outside the disclosure button's hit target.
    func showsInlineAssistantRows(locked: Bool) -> Bool {
        kind == .groupedHistory && !rows.isEmpty && (locked || !supportsActivityExpansion)
    }
}

extension AgentModeChatDetailView {
    var isHigherPriorityScrollMaintenanceActive: Bool {
        smoothPinnedSendState != nil
            || pendingPinnedBottomSource != nil
            || deferredPinnedCorrectionAfterSmoothSend != nil
            || isRehydrateRestoreActive
            || pendingCompressionRestoreStrategy != nil
            || programmaticScrollGate.isInFlight
    }

    var debugCurrentTabLabel: String {
        debugShortID(currentTabID)
    }

    func debugShortID(_ uuid: UUID?) -> String {
        guard let uuid else { return "nil" }
        return String(uuid.uuidString.prefix(8))
    }

    func debugDescription(for phase: AgentTranscriptRehydrateRestorePhase) -> String {
        switch phase {
        case .idle:
            "idle"
        case let .awaitingHydration(tabID, target):
            "awaiting(\(debugShortID(tabID)),target:\(target))"
        case let .awaitingLayout(tabID, presentationRevision, target):
            "awaitingLayout(\(debugShortID(tabID)),rev:\(presentationRevision),target:\(target))"
        case let .driving(tabID, presentationRevision, target):
            "driving(\(debugShortID(tabID)),rev:\(presentationRevision),target:\(target))"
        }
    }

    func debugDescription(for intent: AgentTranscriptScrollIntent) -> String {
        switch intent {
        case let .bottom(animated, reason):
            "bottom(animated:\(animated),reason:\(reason))"
        }
    }

    #if DEBUG
        func assertScrollStateInvariants(caller: String = #function) {
            assert(
                !(isPinnedToLiveBottom && userDetachedAutoFollow),
                "\(caller): pinned AND detached simultaneously"
            )

            if rehydrateRestorePhase == .idle {
                assert(
                    scrollEngine.rehydrate.coldRestoreStartedAt == nil,
                    "\(caller): cold restore timing set while restore is idle"
                )
            }

            if userDetachedAutoFollow, !isPinnedToLiveBottom {
                assert(
                    smoothPinnedSendState == nil,
                    "\(caller): smooth pinned send active while detached"
                )
            }

            if #available(macOS 15.0, *) {
                assert(
                    bottomAffordance.isNearBottom == (scrollMetrics.distanceToBottom <= Self.scrollButtonVisibilityThreshold),
                    "\(caller): modern near-bottom affordance out of sync with raw scroll metrics"
                )
            }

            if pendingBottomScrollOutcome == nil {
                assert(
                    deferredPendingBottomScrollOutcomeTask == nil,
                    "\(caller): deferred bottom outcome task active without a pending outcome"
                )
            }
        }
    #endif

    func resetPinnedBottomRequestState() {
        pinnedMaintenance.reset()
    }

    func invalidatePinnedMaintenance(
        _ reason: AgentTranscriptPinnedMaintenanceInvalidationReason
    ) {
        pinnedMaintenance.invalidate(reason: reason)
    }

    func armPinnedTranscriptChangeSuppression(now: Date = Date()) {
        guard isPinnedToLiveBottom,
              !userDetachedAutoFollow,
              !isInteractionBlockerVisible,
              !isRehydrateRestoreActive
        else {
            return
        }
        pinnedTranscriptChangeSuppressionUntil = now.addingTimeInterval(Self.pinnedTranscriptChangeUpwardIntentLeadWindow)
    }

    func clearPinnedTranscriptChangeSuppression() {
        pinnedTranscriptChangeSuppressionUntil = nil
    }

    func armPinnedIdleTransitionManualDetach(now: Date = Date()) {
        guard isPinnedToLiveBottom,
              !userDetachedAutoFollow,
              !isInteractionBlockerVisible,
              !isRehydrateRestoreActive
        else {
            clearPinnedIdleTransitionManualDetach()
            return
        }
        pinnedIdleTransitionManualDetachUntil = now.addingTimeInterval(Self.pinnedIdleTransitionManualDetachLeadWindow)
    }

    func clearPinnedIdleTransitionManualDetach() {
        pinnedIdleTransitionManualDetachUntil = nil
    }

    func armManualDetachOverride(now: Date = Date()) {
        manualDetachOverrideUntil = now.addingTimeInterval(Self.manualDetachOverrideDuration)
    }

    func clearManualDetachOverride() {
        manualDetachOverrideUntil = nil
    }

    func isManualDetachOverrideActive(now: Date = Date()) -> Bool {
        let isActive = AgentTranscriptManualDetachOverridePolicy.isActive(
            until: manualDetachOverrideUntil,
            now: now
        )
        if !isActive, manualDetachOverrideUntil != nil {
            manualDetachOverrideUntil = nil
        }
        return isActive
    }

    func isPinnedIdleTransitionManualDetachActive(now: Date = Date()) -> Bool {
        guard let pinnedIdleTransitionManualDetachUntil else { return false }
        guard now < pinnedIdleTransitionManualDetachUntil else {
            self.pinnedIdleTransitionManualDetachUntil = nil
            return false
        }
        return true
    }

    func isPinnedTowardHistoryManualIntentFresh(now: Date = Date()) -> Bool {
        guard let lastUserScrollIntentAt,
              now.timeIntervalSince(lastUserScrollIntentAt) <= Self.userScrollIntentFreshnessDuration
        else {
            return false
        }
        return lastUserScrollIntent == .towardHistory
    }

    func shouldSuppressPinnedMaintenanceForFreshIdleBoundaryUpwardIntent(now: Date = Date()) -> Bool {
        isPinnedIdleTransitionManualDetachActive(now: now)
            && isPinnedTowardHistoryManualIntentFresh(now: now)
    }

    func isPinnedTranscriptChangeSuppressionActive(now: Date = Date()) -> Bool {
        guard let pinnedTranscriptChangeSuppressionUntil else { return false }
        guard now < pinnedTranscriptChangeSuppressionUntil else {
            self.pinnedTranscriptChangeSuppressionUntil = nil
            return false
        }
        return true
    }

    func shouldSuppressPinnedTranscriptChangeMaintenance(
        source: PinnedBottomRequestSource,
        now: Date = Date()
    ) -> Bool {
        switch source {
        case .transcriptChangeWhilePinned, .waitingStateChange, .busyStateChange, .bottomClearanceChange:
            break
        default:
            return false
        }
        guard isPinnedToLiveBottom,
              !isUserInteractingWithScroll,
              !isInteractionBlockerVisible,
              !isRehydrateRestoreActive,
              isPinnedTranscriptChangeSuppressionActive(now: now)
              || shouldSuppressPinnedMaintenanceForFreshIdleBoundaryUpwardIntent(now: now)
        else {
            return false
        }
        if let lastUserScrollIntentAt,
           now.timeIntervalSince(lastUserScrollIntentAt) <= Self.userScrollIntentFreshnessDuration,
           lastUserScrollIntent == .towardLiveBottom
        {
            clearPinnedTranscriptChangeSuppression()
            return false
        }
        return true
    }

    func isPinnedBottomProtectionActive(now: Date = Date()) -> Bool {
        guard let pinnedBottomProtectionUntil else { return false }
        guard now < pinnedBottomProtectionUntil else {
            self.pinnedBottomProtectionUntil = nil
            return false
        }
        return true
    }

    func armPinnedBottomProtection(now: Date = Date()) {
        pinnedBottomProtectionUntil = now.addingTimeInterval(Self.pinnedBottomProtectionDuration)
    }

    func clearPinnedBottomProtection() {
        pinnedBottomProtectionUntil = nil
    }

    func clearPendingTranscriptChangePinnedMaintenance() {
        let hasClearablePendingRequest = switch pendingPinnedBottomSource {
        case .transcriptChangeWhilePinned?, .waitingStateChange?, .busyStateChange?, .bottomClearanceChange?:
            true
        default:
            false
        }
        let hasClearableDeferredRequest = switch deferredPinnedCorrectionAfterSmoothSend {
        case .transcriptChangeWhilePinned?, .waitingStateChange?, .busyStateChange?, .bottomClearanceChange?:
            true
        default:
            false
        }
        guard hasClearablePendingRequest || hasClearableDeferredRequest else { return }
        invalidatePinnedMaintenance(.staleSuppression)
    }

    func noteUserScrollIntent(_ direction: DetachedManualScrollDirection, now: Date = Date()) {
        guard direction != .unknown else { return }
        lastUserScrollIntent = direction
        lastUserScrollIntentAt = now
        if isPinnedToLiveBottom,
           !userDetachedAutoFollow,
           !isInteractionBlockerVisible,
           !isRehydrateRestoreActive
        {
            switch direction {
            case .towardHistory:
                armPinnedTranscriptChangeSuppression(now: now)
                armPinnedIdleTransitionManualDetach(now: now)
                cancelPinnedProgrammaticScrollForFreshUpwardIntent()
            case .towardLiveBottom:
                clearPinnedTranscriptChangeSuppression()
                clearPinnedIdleTransitionManualDetach()
            case .unknown:
                break
            }
        }
        handleDetachedAutoFollowManualDirection(direction)
    }

    func handleDetachedAutoFollowManualDirection(_ direction: DetachedManualScrollDirection) {
        guard userDetachedAutoFollow,
              !isPinnedToLiveBottom
        else {
            return
        }
        guard direction == .towardHistory else { return }
        setCurrentAutoFollowArmingState(.disarmedAfterManualDetach)
    }

    func shouldForceRepinDetachedAtActualBottom(metrics: AgentTranscriptScrollMetrics) -> Bool {
        guard !isManualDetachOverrideActive() else {
            return false
        }
        return AgentTranscriptAutoFollowRearmPolicy.shouldForceRepinDetachedAtActualBottom(
            runtime: makeScrollRuntimeState(distanceToBottom: metrics.distanceToBottom),
            actualBottomDistanceThreshold: Self.actualBottomRepinDistanceThreshold
        )
    }

    func shouldRepinDetachedAfterUserScrollSession(
        _ session: AgentTranscriptUserScrollSession,
        finalMetrics: AgentTranscriptScrollMetrics
    ) -> Bool {
        guard !isManualDetachOverrideActive() else {
            return false
        }
        guard userDetachedAutoFollow,
              !isPinnedToLiveBottom,
              !isInteractionBlockerVisible,
              !isRehydrateRestoreActive,
              pendingCompressionRestoreStrategy == nil,
              finalMetrics.distanceToBottom <= Self.repinDistanceThreshold
        else {
            return false
        }
        let madeMeaningfulProgressTowardLiveBottom = AgentTranscriptScrollProgressPolicy.hasMeaningfulManualProgress(
            direction: .towardLiveBottom,
            progress: makeViewportProgress(
                baselineDistanceToBottom: session.baselineMetrics.distanceToBottom,
                baselineVisibleMinY: session.baselineMetrics.visibleMinY,
                currentDistanceToBottom: finalMetrics.distanceToBottom,
                currentVisibleMinY: finalMetrics.visibleMinY
            ),
            distanceThreshold: Self.bottomBoundDetachedRearmMeaningfulProgressThreshold,
            visibleMinYThreshold: Self.bottomBoundDetachedRearmMeaningfulProgressThreshold
        )
        if currentAutoFollowArmingState == .armed {
            return session.baselineMetrics.distanceToBottom > Self.repinDistanceThreshold
                && madeMeaningfulProgressTowardLiveBottom
        }
        guard currentAutoFollowArmingState == .disarmedAfterManualDetach else {
            return false
        }
        let startedNearBottom = session.baselineMetrics.distanceToBottom <= Self.scrollButtonVisibilityThreshold
        return startedNearBottom || madeMeaningfulProgressTowardLiveBottom
    }

    func repinDetachedAfterUserScrollSession(proxy: ScrollViewProxy) {
        pinToLiveBottom()
        beginRepinGrace(reason: .nearBottomReengaged)
        requestScroll(proxy, intent: .bottom(animated: false, reason: .nearBottomReengaged), immediate: true)
    }

    func forceRepinDetachedAtActualBottom(proxy: ScrollViewProxy) {
        pinToLiveBottom()
        beginRepinGrace(reason: .nearBottomReengaged)
        requestScroll(proxy, intent: .bottom(animated: false, reason: .nearBottomReengaged), immediate: true)
    }

    var shouldBreakPinnedProgrammaticScrollForFreshUpwardIntent: Bool {
        isPinnedToLiveBottom
            && !userDetachedAutoFollow
            && !isInteractionBlockerVisible
            && !isRehydrateRestoreActive
            && isPinnedTranscriptChangeSuppressionActive()
    }

    func cancelPinnedProgrammaticScrollForFreshUpwardIntent() {
        guard shouldBreakPinnedProgrammaticScrollForFreshUpwardIntent else { return }
        clearPendingTranscriptChangePinnedMaintenance()
        interruptSmoothPinnedSend(reason: "freshPinnedUpwardWheel")
        cancelPendingScrollWork()
    }

    @discardableResult
    func maybeEagerlyDetachForSuppressedPinnedTranscriptChange() -> Bool {
        guard shouldBreakPinnedProgrammaticScrollForFreshUpwardIntent,
              !isUserInteractingWithScroll,
              scrollMetrics.distanceToBottom > Self.detachDistanceThreshold
        else {
            return false
        }
        clearPendingTranscriptChangePinnedMaintenance()
        cancelPendingScrollWork()
        detachFromLiveBottom(markUserDetached: true)
        clearPinnedTranscriptChangeSuppression()
        return true
    }

    func shouldDetachFromLiveBottomAfterRunBecomesIdle(
        hasTowardHistoryManualIntent: Bool,
        progress: AgentTranscriptViewportProgress,
        now: Date = Date()
    ) -> Bool {
        AgentTranscriptAutoFollowRearmPolicy.shouldDetachFromLiveBottomAfterRunBecomesIdle(
            runtime: makeScrollRuntimeState(distanceToBottom: progress.currentDistanceToBottom),
            idleTransitionArmed: isPinnedIdleTransitionManualDetachActive(now: now),
            hasTowardHistoryManualIntent: hasTowardHistoryManualIntent,
            progress: progress,
            minimumEscapeDistance: Self.pinnedIdleTransitionManualDetachDistanceThreshold
        )
    }

    func shouldDetachFromLiveBottomAfterRunBecomesIdle(
        oldMetrics: AgentTranscriptScrollMetrics,
        newMetrics: AgentTranscriptScrollMetrics,
        now: Date = Date()
    ) -> Bool {
        shouldDetachFromLiveBottomAfterRunBecomesIdle(
            hasTowardHistoryManualIntent: isPinnedTowardHistoryManualIntentFresh(now: now),
            progress: makeViewportProgress(
                baselineDistanceToBottom: oldMetrics.distanceToBottom,
                baselineVisibleMinY: oldMetrics.visibleMinY,
                currentDistanceToBottom: newMetrics.distanceToBottom,
                currentVisibleMinY: newMetrics.visibleMinY
            ),
            now: now
        )
    }

    func resolveIdleBoundaryDetachIfNeeded(
        currentMetrics: AgentTranscriptScrollMetrics,
        now: Date = Date()
    ) -> Bool {
        guard isPinnedToLiveBottom,
              !userDetachedAutoFollow,
              !isInteractionBlockerVisible,
              !isRehydrateRestoreActive,
              !programmaticScrollGate.isInFlight,
              isPinnedIdleTransitionManualDetachActive(now: now),
              let resolvedProgress = AgentTranscriptIdleBoundaryProgressResolver.resolve(
                  activeSession: activeUserScrollSession,
                  lastCompletedSession: lastCompletedUserScrollSession,
                  currentMetrics: currentMetrics,
                  now: now,
                  freshnessWindow: Self.pinnedIdleTransitionManualDetachLeadWindow
              ),
              shouldDetachFromLiveBottomAfterRunBecomesIdle(
                  hasTowardHistoryManualIntent: resolvedProgress.hasTowardHistoryManualIntent,
                  progress: resolvedProgress.progress,
                  now: now
              )
        else {
            return false
        }
        invalidatePinnedMaintenance(.idleBoundaryDetachResolved)
        cancelPendingScrollWork()
        detachFromLiveBottom(markUserDetached: true)
        clearPinnedIdleTransitionManualDetach()
        return true
    }

    func clearLiveTranscriptViewportCaptureState(shouldResetDetachedRebaseTracking: Bool) {
        clearPendingDetachedSettleCaptureState()
        detachedPresentationRevisionCheckToken &+= 1
        if shouldResetDetachedRebaseTracking {
            resetDetachedRebaseTracking()
        }
        #if DEBUG
            assertScrollStateInvariants()
        #endif
    }

    func mergedPinnedBottomSource(
        _ current: PinnedBottomRequestSource?,
        with incoming: PinnedBottomRequestSource
    ) -> PinnedBottomRequestSource {
        guard let current else { return incoming }
        if incoming.priority < current.priority {
            return incoming
        }
        if incoming.priority == current.priority {
            return incoming
        }
        return current
    }

    func queueDeferredPinnedCorrection(_ source: PinnedBottomRequestSource) {
        deferredPinnedCorrectionAfterSmoothSend = mergedPinnedBottomSource(
            deferredPinnedCorrectionAfterSmoothSend,
            with: source == .smoothSend ? .bottomClearanceChange : source
        )
    }

    func flushDeferredPinnedCorrectionAfterSmoothSendIfNeeded(proxy: ScrollViewProxy) {
        let deferredSource = deferredPinnedCorrectionAfterSmoothSend
        guard let source = deferredSource ?? (!isNearBottom ? .bottomClearanceChange : nil) else { return }
        deferredPinnedCorrectionAfterSmoothSend = nil
        #if DEBUG
            if isStressHarnessEnabled {
                noteStressHarness("Flushing deferred pinned correction: source=\(source) distance=\(Int(scrollMetrics.distanceToBottom)) nearBottom=\(isNearBottom)")
            }
        #endif
        noteSmoothPinnedSendCorrectiveScroll()
        if smoothPinnedSendState != nil,
           source == .transcriptChangeWhilePinned,
           isPinnedToLiveBottom,
           !isNearBottom,
           !programmaticScrollGate.isInFlight,
           !isInteractionBlockerVisible,
           !isUserInteractingWithScroll,
           !isRehydrateRestoreActive
        {
            pendingPinnedBottomSource = nil
            pinnedBottomMaintenanceGate.cancel()
            #if DEBUG
                if isStressHarnessEnabled {
                    noteStressHarness("Direct corrective catch-up: source=\(source) distance=\(Int(scrollMetrics.distanceToBottom))")
                }
            #endif
            let correctiveRequest = pinnedMaintenance.makeRequest(source: .transcriptChangeWhilePinned)
            notePinnedBottomRequest()
            requestScroll(
                proxy,
                intent: .bottom(animated: false, reason: .transcriptChangeWhilePinned),
                immediate: true,
                pinnedMaintenanceGeneration: correctiveRequest.generation
            )
            return
        }
        requestPinnedLiveBottom(proxy: proxy, source: source)
    }

    func notePinnedBottomRequest() {
        lastPinnedBottomRequestAt = Date()
    }

    func requestPinnedLiveBottomForTranscriptChange(proxy: ScrollViewProxy) {
        let presentationRevision = currentTranscriptPresentationRevision
        guard lastTranscriptChangePinnedMaintenanceRevision != presentationRevision else { return }
        lastTranscriptChangePinnedMaintenanceRevision = presentationRevision
        requestPinnedLiveBottom(proxy: proxy, source: .transcriptChangeWhilePinned)
    }

    func isPinnedMaintenanceReason(_ reason: AgentTranscriptScrollReason) -> Bool {
        switch reason {
        case .transcriptChangeWhilePinned, .waitingStateChange, .busyStateChange, .bottomClearanceChange, .nearBottomReengaged, .userSendWhilePinned, .userSendWhileDetached:
            true
        default:
            false
        }
    }

    func cancelDetachedPresentationRevisionCheck() {
        detachedPresentationRevisionCheckToken &+= 1
    }

    func shouldSuppressGeometryDrivenPinnedDetach(now: Date = Date()) -> Bool {
        if pendingPinnedBottomSource != nil || deferredPinnedCorrectionAfterSmoothSend != nil || programmaticScrollGate.isInFlight {
            return true
        }
        if let lastPinnedBottomRequestAt, now.timeIntervalSince(lastPinnedBottomRequestAt) <= 0.25 {
            return true
        }
        if let lastBottomSettleAt, now.timeIntervalSince(lastBottomSettleAt) <= 0.25 {
            return true
        }
        return false
    }

    func shouldCoalesceVisibleBlockChurnDuringStagedSmoothSend(now: Date = Date()) -> Bool {
        guard smoothPinnedSendState?.phase == .preservingBottomBeforeAnimation else { return false }
        if pendingPinnedBottomSource == .transcriptChangeWhilePinned {
            return true
        }
        if programmaticScrollGate.isInFlight {
            return true
        }
        if let lastBottomSettleAt,
           now.timeIntervalSince(lastBottomSettleAt) < Self.stagedSmoothSendStabilizationDelay
        {
            return true
        }
        return false
    }

    func shouldCoalesceTranscriptChangePinnedMaintenanceDuringStagedSmoothSend(now: Date = Date()) -> Bool {
        guard smoothPinnedSendState?.phase == .preservingBottomBeforeAnimation else { return false }
        if pendingPinnedBottomSource == .transcriptChangeWhilePinned {
            return true
        }
        if programmaticScrollGate.isInFlight {
            return true
        }
        if let lastPinnedBottomRequestAt,
           now.timeIntervalSince(lastPinnedBottomRequestAt) < Self.stagedSmoothSendStabilizationDelay
        {
            return true
        }
        return false
    }

    func requestPinnedLiveBottom(
        proxy: ScrollViewProxy,
        source: PinnedBottomRequestSource
    ) {
        guard isPinnedToLiveBottom,
              !isInteractionBlockerVisible,
              !isUserInteractingWithScroll,
              !isRehydrateRestoreActive
        else {
            return
        }
        if shouldSuppressPinnedTranscriptChangeMaintenance(source: source) {
            clearPendingTranscriptChangePinnedMaintenance()
            if maybeEagerlyDetachForSuppressedPinnedTranscriptChange() {
                return
            }
            return
        }
        if shouldSuppressPinnedMaintenanceWhileExplicitBottomOutcomePending(source: source) {
            #if DEBUG
                if isStressHarnessEnabled {
                    noteStressHarness(
                        "Suppressed pinned maintenance during explicit bottom outcome: source=\(source) distance=\(Int(scrollMetrics.distanceToBottom))"
                    )
                }
            #endif
            return
        }
        if source == .smoothSend {
            let smoothSendRequest = pinnedMaintenance.makeRequest(source: source)
            pinnedBottomMaintenanceGate.cancel()
            pendingPinnedMaintenanceRequest = nil
            notePinnedBottomRequest()
            requestScroll(
                proxy,
                intent: .bottom(animated: true, reason: source.scrollReason),
                immediate: true,
                pinnedMaintenanceGeneration: smoothSendRequest.generation
            )
            return
        }

        if let pendingBottomScrollOutcome {
            let observingPinnedFollow = isPinnedToLiveBottom
                && !userDetachedAutoFollow
                && pendingBottomScrollOutcome.tabID == currentTabID
                && pendingBottomScrollOutcome.source == .pinnedFollowMaintenance
            let pinnedFollowNeedsCorrectiveRetry = observingPinnedFollow
                && pendingBottomScrollOutcome.didExecute
                && scrollMetrics.distanceToBottom > Self.scrollToBottomSuccessDistanceThreshold
            if !pinnedFollowNeedsCorrectiveRetry {
                return
            }
        }

        if let suppressionUntil = bottomClearanceSuppressionUntil,
           source == .bottomClearanceChange,
           Date() < suppressionUntil,
           isNearBottom
        {
            return
        }

        if source == .transcriptChangeWhilePinned,
           shouldCoalesceTranscriptChangePinnedMaintenanceDuringStagedSmoothSend()
        {
            #if DEBUG
                if isStressHarnessEnabled {
                    noteStressHarness(
                        "Coalesced transcript-change pinned maintenance during staged send: pending=\(String(describing: pendingPinnedBottomSource)) inFlight=\(programmaticScrollGate.isInFlight)"
                    )
                }
            #endif
            return
        }

        let isAnimatingSmoothPinnedSend = smoothPinnedSendState?.phase == .animatingToBottom
            && isSmoothPinnedSendActive(for: currentTabID)
        if isAnimatingSmoothPinnedSend, programmaticScrollGate.isInFlight {
            queueDeferredPinnedCorrection(source)
            return
        }

        let mergedSource = mergedPinnedBottomSource(pendingPinnedBottomSource, with: source)
        let mergedRequest = pinnedMaintenance.makeRequest(source: mergedSource)
        pendingPinnedMaintenanceRequest = mergedRequest
        let shouldFlushImmediately = mergedSource != .smoothSend
            && !isAnimatingSmoothPinnedSend
            && !programmaticScrollGate.isInFlight
        if shouldFlushImmediately {
            pendingPinnedMaintenanceRequest = nil
            bottomClearanceSuppressionUntil = Date().addingTimeInterval(0.20)
            #if DEBUG
                if isStressHarnessEnabled {
                    noteStressHarness("Pinned maintenance flushed immediately: source=\(mergedSource) distance=\(Int(scrollMetrics.distanceToBottom))")
                }
            #endif
            notePinnedBottomRequest()
            requestScroll(
                proxy,
                intent: .bottom(animated: false, reason: mergedSource.scrollReason),
                immediate: true,
                pinnedMaintenanceGeneration: mergedRequest.generation
            )
            return
        }
        pinnedBottomMaintenanceGate.schedule(after: mergedSource.gateDelay) {
            let requestToFlush = pendingPinnedMaintenanceRequest ?? pinnedMaintenance.makeRequest(source: mergedSource)
            let sourceToFlush = requestToFlush.source
            guard isPinnedToLiveBottom,
                  !isInteractionBlockerVisible,
                  !isUserInteractingWithScroll,
                  !isRehydrateRestoreActive,
                  pinnedMaintenance.isCurrent(requestToFlush)
            else {
                pendingPinnedMaintenanceRequest = nil
                return
            }
            let isAnimatingSmoothPinnedSend = smoothPinnedSendState?.phase == .animatingToBottom
                && isSmoothPinnedSendActive(for: currentTabID)
            if isAnimatingSmoothPinnedSend, programmaticScrollGate.isInFlight {
                queueDeferredPinnedCorrection(sourceToFlush)
                pendingPinnedMaintenanceRequest = nil
                return
            }
            pendingPinnedMaintenanceRequest = nil
            bottomClearanceSuppressionUntil = Date().addingTimeInterval(0.20)
            notePinnedBottomRequest()
            requestScroll(
                proxy,
                intent: .bottom(animated: false, reason: sourceToFlush.scrollReason),
                immediate: true,
                pinnedMaintenanceGeneration: requestToFlush.generation
            )
        }
    }

    func resetDetachedRebaseTracking() {
        detachedRebase.candidateKey = nil
        detachedRebase.candidateFirstSeenAt = nil
        detachedRebase.lastRestoreKey = nil
        detachedRebase.missingLiveAuthorityCount = 0
    }

    func debugDescription(for strategy: AgentTranscriptCompressionRestoreStrategy?) -> String {
        guard let strategy else { return "nil" }
        switch strategy {
        case .preserveBottom:
            return "preserveBottom"
        case let .restoreAnchor(anchor):
            return "restoreAnchor(\(anchor))"
        }
    }

    #if DEBUG
        func debugConsoleStateSummary() -> String {
            let topBlock = stressHarness?.readingProbe?.tracker.anchorBlockID ?? "nil"
            let pendingSource = pendingPinnedBottomSource.map(String.init(describing:)) ?? "nil"
            let deferredSource = deferredPinnedCorrectionAfterSmoothSend.map(String.init(describing:)) ?? "nil"
            let lastIntent = stressTelemetryState.lastScrollIntentReason ?? "nil"
            let lastSettled = stressTelemetryState.lastSettledBottomReason ?? "nil"
            return "tab=\(debugShortID(currentTabID)) pinned=\(isPinnedToLiveBottom) detached=\(userDetachedAutoFollow) nearBottom=\(isNearBottom) distance=\(Int(scrollMetrics.distanceToBottom)) canHistory=\(canScrollTowardHistory) canBottom=\(canScrollTowardLiveBottom) interacting=\(isUserInteractingWithScroll) userPhase=\(currentUserScrollPhase.rawValue) sessionActive=\(activeUserScrollSession != nil) inFlight=\(programmaticScrollGate.isInFlight) blocker=\(isInteractionBlockerVisible) topBlock=\(topBlock) pendingSource=\(pendingSource) deferredSource=\(deferredSource) lastIntent=\(lastIntent) lastSettled=\(lastSettled) rows=\(renderedTranscriptRows.count) blocks=\(visibleTranscriptBlocks.count)"
        }

        func debugConsoleLog(_ event: String, details: @autoclosure () -> String = "") {
            guard false else { return } // Logs disabled
            let resolvedDetails = details().trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = debugConsoleStateSummary()
            if resolvedDetails.isEmpty {
                print("[AgentTranscriptScroll] \(event) | \(summary)")
            } else {
                print("[AgentTranscriptScroll] \(event) | \(resolvedDetails) | \(summary)")
            }
        }

        func shouldEmitConsoleDebugLog(for event: String) -> Bool {
            switch event {
            case "onAppear",
                 "onChange currentTabID",
                 "onChange transcriptItems",
                 "onChange visibleTranscriptBlocks",
                 "onChange restoreSignal",
                 "onChange rehydrateRestorePhase",
                 "scrollGeometry",
                 "scrollPhase",
                 "requestScroll suppressed during rehydrate",
                 "requestScroll scheduled",
                 "requestScroll executing",
                 "requestScroll settled",
                 "requestScroll aborted tab mismatch",
                 "requestScroll aborted revision gate",
                 "cancelPendingScrollWork":
                true
            default:
                false
            }
        }
    #endif

    func debugLog(_ event: String, details: @autoclosure () -> String = "") {
        #if DEBUG
            guard shouldEmitConsoleDebugLog(for: event) else { return }
            debugConsoleLog(event, details: details())
        #else
            _ = event
            _ = details()
        #endif
    }

    var isStressHarnessEnabled: Bool {
        #if DEBUG
            stressHarness != nil
        #else
            false
        #endif
    }

    var shouldShowStressForceDetachButton: Bool {
        #if DEBUG
            guard let stressHarness else { return false }
            return stressHarness.configuration.showOverlay && !userDetachedAutoFollow
        #else
            false
        #endif
    }

    func noteStressHarness(_ message: String) {
        #if DEBUG
            stressHarness?.note(message)
        #endif
    }

    #if DEBUG
        /// Reading state used by the stress harness reading-position telemetry.
        var stressReadingContext: AgentChatStressReadingPositionTracker.Context {
            .init(
                isDetachedReading: userDetachedAutoFollow && !isPinnedToLiveBottom,
                hasUserScrollInput: isUserInteractingWithScroll || activeUserScrollSession != nil,
                isProgrammaticScrollInFlight: programmaticScrollGate.isInFlight || isRehydrateRestoreActive
            )
        }

        func recordStressReadingFrame(blockID: String, frame: CGRect) {
            guard let readingProbe = stressHarness?.readingProbe else { return }
            guard let shift = readingProbe.recordFrame(blockID: blockID, frame: frame, context: stressReadingContext) else {
                return
            }
            noteStressHarness(
                "Position shift while reading: block=\(blockID) shift=\(String(format: "%.1f", shift)) count=\(readingProbe.tracker.positionShiftWhileReadingCount) distance=\(Int(scrollMetrics.distanceToBottom))"
            )
        }

        /// Counts programmatic bottom scrolls that execute while the user is reading detached history.
        func recordStressSnapBackIfNeeded(_ intent: AgentTranscriptScrollIntent) {
            guard isStressHarnessEnabled,
                  case let .bottom(_, reason) = intent,
                  userDetachedAutoFollow,
                  !isPinnedToLiveBottom
            else {
                return
            }
            // Legitimate bottom scrolls (bottom button, send while detached) call pinToLiveBottom()
            // before scrolling, so any bottom scroll that runs while still detached is a snap-back.
            stressTelemetryState.snapBackWhileReadingCount += 1
            noteStressHarness(
                "Snap-back while reading: reason=\(reason) distance=\(Int(scrollMetrics.distanceToBottom)) count=\(stressTelemetryState.snapBackWhileReadingCount)"
            )
        }
    #endif

    var stressHarnessCatastrophicJumpThresholdPoints: CGFloat? {
        #if DEBUG
            stressHarness?.configuration.catastrophicJumpThresholdPoints
        #else
            nil
        #endif
    }

    var stressHarnessCatastrophicHistoricalExposureBlockThreshold: Int? {
        #if DEBUG
            stressHarness?.configuration.catastrophicHistoricalExposureBlockThreshold
        #else
            nil
        #endif
    }

    var supportsAutoScroll: Bool {
        if #available(macOS 15.0, *) {
            return true
        }
        return false
    }

    var baseInputBarHeight: CGFloat {
        ComposerChrome<EmptyView, EmptyView>.baseBarHeight + AgentInputBar.footerHeight
    }

    var isNearBottom: Bool {
        if #available(macOS 15.0, *) {
            return bottomAffordance.isNearBottom
        }
        return legacyIsNearBottom
    }

    var isRehydrateRestoreActive: Bool {
        rehydrateRestorePhase.isActive && rehydrateRestorePhase.tabID == currentTabID
    }

    var isScrollResponsivenessSuppressed: Bool {
        guard let suppressedUntil = scrollEngine.rehydrate.scrollResponsivenessSuppressedUntil else { return false }
        return Date() < suppressedUntil
    }

    var transcriptSnapshot: AgentTranscriptUISnapshot {
        let snapshot = transcriptUI.snapshot
        guard snapshot.currentTabID == currentTabID else { return .empty }
        return snapshot
    }

    var runInteractionSnapshot: AgentRunInteractionUISnapshot {
        let snapshot = runInteractionUI.snapshot
        guard snapshot.currentTabID == currentTabID else { return .empty }
        return snapshot
    }

    var statusPillsSnapshot: AgentStatusPillsSnapshot {
        let snapshot = statusPillsUI.snapshot
        guard snapshot.currentTabID == currentTabID else { return .empty }
        return snapshot
    }

    var selectedWorkflow: AgentWorkflowDefinition? {
        statusPillsSnapshot.selectedWorkflow
    }

    var transcriptPresentation: AgentTranscriptPresentationSnapshot {
        transcriptSnapshot.presentation
    }

    var isCurrentTranscriptPresentationHydrated: Bool {
        transcriptSnapshot.isHydrated
    }

    var currentTranscriptPresentationRevision: Int {
        transcriptSnapshot.presentationRevision
    }

    var restoreSignal: AgentTranscriptRestoreSignal {
        .init(
            tabID: transcriptPresentation.tabID,
            bindingsHydrated: transcriptPresentation.bindingsHydrated,
            presentationRevision: transcriptPresentation.revision
        )
    }

    var shouldShowStreamingHistoryIndicator: Bool {
        canRevealCompressedHistory && !usesCompressedHistory
    }

    var canRevealCompressedHistory: Bool {
        transcriptPresentation.archivedHistoryState.hasArchivedHistory
    }

    var usesCompressedHistory: Bool {
        transcriptPresentation.isCompressedHistoryRevealed && canRevealCompressedHistory
    }

    var dynamicSummaryLockTargetTurnID: UUID? {
        transcriptPresentation.metadata.dynamicSummaryLockTargetTurnID
    }

    var visibleTranscriptBlocks: [AgentTranscriptRenderBlock] {
        transcriptPresentation.visibleBlocks
    }

    func persistedTranscriptBlockExpansion(for block: AgentTranscriptRenderBlock) -> Bool {
        guard block.supportsActivityExpansion else { return false }
        return transcriptBlockExpansion[block.id] ?? (block.defaultPresentation == .expanded)
    }

    func isDynamicToolSummaryBlock(_ block: AgentTranscriptRenderBlock) -> Bool {
        block.kind == .activityCluster || block.kind == .groupedHistory
    }

    func isDynamicSummaryLockTarget(_ block: AgentTranscriptRenderBlock) -> Bool {
        block.turnID == dynamicSummaryLockTargetTurnID
            && isDynamicToolSummaryBlock(block)
    }

    func isTranscriptBlockExpanded(
        _ block: AgentTranscriptRenderBlock,
        respectDynamicSummaryLock: Bool = true
    ) -> Bool {
        if respectDynamicSummaryLock,
           isDynamicSummaryLockTarget(block)
        {
            return false
        }
        guard block.supportsActivityExpansion else { return false }
        return persistedTranscriptBlockExpansion(for: block)
    }

    func expandedDynamicToolSummaryBlockCount(assumeUnlocked: Bool = false) -> Int {
        visibleTranscriptBlocks.reduce(into: 0) { count, block in
            guard isDynamicToolSummaryBlock(block) else { return }
            if isTranscriptBlockExpanded(block, respectDynamicSummaryLock: !assumeUnlocked) {
                count += 1
            }
        }
    }

    func renderedRows(for block: AgentTranscriptRenderBlock) -> [AgentChatItem] {
        switch block.kind {
        case .activityCluster:
            return isTranscriptBlockExpanded(block) ? block.rows : []
        case .groupedHistory:
            if block.showsInlineAssistantRows(locked: isDynamicSummaryLockTarget(block)) { return block.rows }
            guard isTranscriptBlockExpanded(block), let groupedHistory = block.groupedHistory else { return [] }
            return groupedHistory.sections.flatMap { section in
                section.childBlocks.flatMap { renderedRows(for: $0) }
            }
        case .request, .standaloneAssistant, .standaloneTool, .standaloneNote, .middleSummary, .conclusion:
            return block.rows
        case .collapsedHistoryRange:
            return []
        }
    }

    var renderedTranscriptRows: [AgentChatItem] {
        visibleTranscriptBlocks.flatMap(renderedRows(for:))
    }

    func transcriptRenderMetadata(for rows: [AgentChatItem]) -> AgentTranscriptPresentationMetadata {
        let snapshotMetadata = transcriptPresentation.metadata
        let (activeContextBuilderCallID, activeContextBuilderResultID) = activeContextBuilderItems(in: rows)
        let mostRecentEditID = rows.last(where: isAutoExpandableEditToolResult)?.id
        return .init(
            latestUserMessageID: snapshotMetadata.latestUserMessageID,
            latestTurnID: snapshotMetadata.latestTurnID,
            dynamicSummaryLockTargetTurnID: snapshotMetadata.dynamicSummaryLockTargetTurnID,
            recentAssistantItemIDs: snapshotMetadata.recentAssistantItemIDs,
            activeContextBuilderCallItemID: activeContextBuilderCallID,
            activeContextBuilderResultItemID: activeContextBuilderResultID,
            mostRecentEditItemID: mostRecentEditID
        )
    }

    func transcriptRenderMetadata(for blocks: [AgentTranscriptRenderBlock]) -> AgentTranscriptPresentationMetadata {
        let snapshotMetadata = transcriptPresentation.metadata
        if transcriptBlockExpansion.isEmpty,
           let cached = transcriptSnapshot.renderEntries?.defaultRenderMetadata
        {
            return .init(
                latestUserMessageID: snapshotMetadata.latestUserMessageID,
                latestTurnID: snapshotMetadata.latestTurnID,
                dynamicSummaryLockTargetTurnID: snapshotMetadata.dynamicSummaryLockTargetTurnID,
                recentAssistantItemIDs: snapshotMetadata.recentAssistantItemIDs,
                activeContextBuilderCallItemID: cached.activeContextBuilderCallItemID,
                activeContextBuilderResultItemID: cached.activeContextBuilderResultItemID,
                mostRecentEditItemID: cached.mostRecentEditItemID
            )
        }
        var latestContextBuilderCall: AgentChatItem?
        var latestContextBuilderResult: AgentChatItem?
        var mostRecentEditID: UUID?

        func inspect(_ item: AgentChatItem) {
            if mostRecentEditID == nil, isAutoExpandableEditToolResult(item) {
                mostRecentEditID = item.id
            }
            if item.kind == .toolCall, latestContextBuilderCall == nil,
               normalizedToolCardName(item.toolName) == "context_builder"
            {
                latestContextBuilderCall = item
            } else if item.kind == .toolResult, latestContextBuilderResult == nil,
                      normalizedToolCardName(item.toolName) == "context_builder"
            {
                latestContextBuilderResult = item
            }
        }

        func visitBlockReversed(_ block: AgentTranscriptRenderBlock) {
            switch block.kind {
            case .activityCluster:
                guard isTranscriptBlockExpanded(block) else { return }
                for item in block.rows.reversed() {
                    inspect(item)
                    if mostRecentEditID != nil, latestContextBuilderCall != nil, latestContextBuilderResult != nil {
                        return
                    }
                }
            case .groupedHistory:
                guard isTranscriptBlockExpanded(block), let groupedHistory = block.groupedHistory else { return }
                for section in groupedHistory.sections.reversed() {
                    for child in section.childBlocks.reversed() {
                        visitBlockReversed(child)
                        if mostRecentEditID != nil, latestContextBuilderCall != nil, latestContextBuilderResult != nil {
                            return
                        }
                    }
                }
            case .request, .standaloneAssistant, .standaloneTool, .standaloneNote, .middleSummary, .conclusion:
                for item in block.rows.reversed() {
                    inspect(item)
                    if mostRecentEditID != nil, latestContextBuilderCall != nil, latestContextBuilderResult != nil {
                        return
                    }
                }
            case .collapsedHistoryRange:
                return
            }
        }

        for block in blocks.reversed() {
            visitBlockReversed(block)
            if mostRecentEditID != nil, latestContextBuilderCall != nil, latestContextBuilderResult != nil {
                break
            }
        }

        let activeContextBuilderCallID: UUID? = {
            guard let call = latestContextBuilderCall else { return nil }
            if let result = latestContextBuilderResult, result.sequenceIndex > call.sequenceIndex {
                return nil
            }
            return call.id
        }()
        let activeContextBuilderResultID: UUID? = {
            guard let result = latestContextBuilderResult else { return nil }
            if let call = latestContextBuilderCall, call.sequenceIndex > result.sequenceIndex {
                return nil
            }
            return result.id
        }()

        return .init(
            latestUserMessageID: snapshotMetadata.latestUserMessageID,
            latestTurnID: snapshotMetadata.latestTurnID,
            dynamicSummaryLockTargetTurnID: snapshotMetadata.dynamicSummaryLockTargetTurnID,
            recentAssistantItemIDs: snapshotMetadata.recentAssistantItemIDs,
            activeContextBuilderCallItemID: activeContextBuilderCallID,
            activeContextBuilderResultItemID: activeContextBuilderResultID,
            mostRecentEditItemID: mostRecentEditID
        )
    }

    var canScrollTowardHistory: Bool {
        scrollMetrics.visibleMinY > Self.rawScrollHistoryAvailabilityEpsilon
    }

    var canScrollTowardLiveBottom: Bool {
        userDetachedAutoFollow
            && !isPinnedToLiveBottom
            && scrollMetrics.distanceToBottom > Self.scrollToBottomSuccessDistanceThreshold
    }

    var currentAutoFollowArmingState: AgentModeViewModel.AgentTranscriptAutoFollowArmingState {
        guard let currentTabID else {
            return .armed
        }
        let followBindingState = transcriptSnapshot.followBindingState
        guard followBindingState.tabID == currentTabID else {
            return .armed
        }
        return followBindingState.armingState
    }

    var isDetachedAutoFollowRepinArmed: Bool {
        currentAutoFollowArmingState == .armed
    }

    func setCurrentAutoFollowArmingState(_ state: AgentModeViewModel.AgentTranscriptAutoFollowArmingState) {
        guard let currentTabID,
              transcriptSnapshot.followBindingState.armingState != state
        else {
            return
        }
        agentModeVM.setTranscriptAutoFollowArmingState(tabID: currentTabID, state: state)
    }

    func makeScrollRuntimeState(distanceToBottom: CGFloat? = nil) -> AgentTranscriptScrollRuntimeState {
        AgentTranscriptScrollRuntimeState(
            armingState: currentAutoFollowArmingState,
            isPinnedToLiveBottom: isPinnedToLiveBottom,
            isDetachedFromLiveBottom: userDetachedAutoFollow,
            isUserInteractingWithScroll: isUserInteractingWithScroll,
            isInteractionBlocked: isInteractionBlockerVisible,
            isRehydrateRestoreActive: isRehydrateRestoreActive,
            isProgrammaticScrollInFlight: programmaticScrollGate.isInFlight,
            canScrollTowardHistory: canScrollTowardHistory,
            canScrollTowardLiveBottom: canScrollTowardLiveBottom,
            distanceToBottom: distanceToBottom ?? scrollMetrics.distanceToBottom
        )
    }

    var scrollRuntimeState: AgentTranscriptScrollRuntimeState {
        makeScrollRuntimeState()
    }

    func makeViewportProgress(
        baselineDistanceToBottom: CGFloat,
        baselineVisibleMinY: CGFloat,
        currentDistanceToBottom: CGFloat? = nil,
        currentVisibleMinY: CGFloat? = nil
    ) -> AgentTranscriptViewportProgress {
        AgentTranscriptViewportProgress(
            baselineDistanceToBottom: baselineDistanceToBottom,
            currentDistanceToBottom: currentDistanceToBottom ?? scrollMetrics.distanceToBottom,
            baselineVisibleMinY: baselineVisibleMinY,
            currentVisibleMinY: currentVisibleMinY ?? scrollMetrics.visibleMinY
        )
    }

    var workingTranscriptBlockIDs: Set<String> {
        Set(transcriptPresentation.workingBlocks.map(\.id))
    }

    var firstWorkingBlockAnchor: AgentTranscriptAnchor? {
        transcriptPresentation.workingBlocks.first?.primaryAnchor
    }

    var latestTranscriptUserItem: AgentChatItem? {
        transcriptPresentation.workingRows.last(where: { $0.kind == .user })
    }

    var latestTranscriptUserMessageID: UUID? {
        latestTranscriptUserItem?.id
    }

    var pendingApprovalID: UUID? {
        runInteractionSnapshot.pendingApproval?.id
    }

    var pendingCodexHookReviewID: UUID? {
        runInteractionSnapshot.pendingCodexHookReview?.id
    }

    var pendingMCPElicitationID: UUID? {
        runInteractionSnapshot.pendingMCPElicitationRequest?.id
    }

    var pendingApplyEditsReviewID: UUID? {
        runInteractionSnapshot.pendingApplyEditsReview?.id
    }

    var isInteractionBlockerVisible: Bool {
        pendingCodexHookReviewID != nil
            || pendingApprovalID != nil
            || pendingMCPElicitationID != nil
            || pendingApplyEditsReviewID != nil
    }
}
