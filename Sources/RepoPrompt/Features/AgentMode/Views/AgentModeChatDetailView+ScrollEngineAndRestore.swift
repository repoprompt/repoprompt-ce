import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext
import SwiftUI

extension AgentModeChatDetailView {
    var topSentinel: some View {
        Color.clear
            .frame(height: 1)
            .id("topSentinel")
    }

    var bottomTarget: some View {
        Color.clear
            .frame(height: max(1, transcriptBottomClearance))
            .id(SwiftUITranscriptScrollDriver.bottomTargetID)
    }

    var shouldShowRunningIndicator: Bool {
        runInteractionSnapshot.isAgentBusy && runInteractionSnapshot.runState == .running
    }

    var isRunWaitingForInput: Bool {
        switch runInteractionSnapshot.runState {
        case .waitingForUser, .waitingForQuestion, .waitingForApproval: true
        default: false
        }
    }

    /// Mirrors the interaction-card chain in `messageRowsContent`.
    var hasVisibleRunInteractionCard: Bool {
        let snapshot = runInteractionSnapshot
        return snapshot.pendingCodexHookReview != nil
            || snapshot.pendingApplyEditsReview != nil
            || snapshot.pendingWorktreeMergeReview != nil
            || snapshot.pendingApproval != nil
            || snapshot.pendingMCPElicitationRequest != nil
            || snapshot.pendingUserInputRequest != nil
            || snapshot.pendingAskUser != nil
            || snapshot.activeWorktreeMergeConflict != nil
    }

    var runningIndicatorSlot: some View {
        AgentReservedIndicatorSlot(
            isShown: shouldShowRunningIndicator,
            reservedHeight: runningIndicatorReservedHeight
        ) {
            runningIndicator
        }
    }

    var runningIndicator: some View {
        AgentTranscriptRunningIndicatorView(
            statusText: runInteractionSnapshot.runningStatusText ?? "Thinking…",
            runStartedAt: runInteractionSnapshot.activeAgentRunStartedAt,
            isWindowFocused: agentWindowIsFocused,
            fontPreset: fontPreset
        )
    }

    @ViewBuilder
    var versionedBottomSentinel: some View {
        if #unavailable(macOS 15.0) {
            Color.clear
                .frame(height: 1)
                .id("bottomSentinel")
                .onAppear {
                    scrollEngine.historyPrepend.navigationResponseID = nil
                    legacyIsNearBottom = true
                    recordCurrentRehydrateLayoutSample()
                    finishRehydrateRestoreIfSettled()
                }
                .onDisappear {
                    legacyIsNearBottom = false
                }
        }
    }

    var shouldShowScrollToBottomButton: Bool {
        !isPinnedToLiveBottom || !isNearBottom
    }

    var shouldShowScrollToTopButton: Bool {
        guard transcriptSnapshot.panePresentation == .transcript, !visibleTranscriptBlocks.isEmpty else { return false }
        if #unavailable(macOS 15.0) { return true }
        return hasLoadableOlderHistory || scrollMetrics.visibleMinY > 120
    }

    var hasCollapsedHistoryRangeBlock: Bool {
        !isTranscriptWindowExpanded && transcriptNavigation.hasCollapsedRange
    }

    var hasLoadableOlderHistory: Bool {
        hasCollapsedHistoryRangeBlock || shouldShowStreamingHistoryIndicator
    }

    var shouldShowBeginningOfRetainedHistoryIndicator: Bool {
        transcriptSnapshot.panePresentation == .transcript
            && !hasLoadableOlderHistory
            && (usesCompressedHistory || isTranscriptWindowExpanded)
            && visibleTranscriptBlocks.count > 12
    }

    var streamingHistoryIndicator: some View {
        AgentTranscriptHistoryTopBanner(fontPreset: fontPreset) {
            loadOlderHistoryPreservingAnchor()
        }
    }

    var beginningOfRetainedHistoryIndicator: some View {
        AgentTranscriptRetainedHistoryStartDivider(fontPreset: fontPreset)
    }

    func collapsedHistoryRangeRow(for block: AgentTranscriptRenderBlock) -> some View {
        AgentTranscriptCollapsedHistoryRangeButton(
            hiddenTurnCount: block.collapsedHistoryRange?.hiddenTurnCount ?? 0,
            fontPreset: fontPreset
        ) {
            loadOlderHistoryPreservingAnchor()
        }
    }

    func shouldAbortPinnedMaintenanceScrollExecution(_ intent: AgentTranscriptScrollIntent) -> Bool {
        guard case let .bottom(_, reason) = intent else {
            return false
        }
        switch reason {
        case .transcriptChangeWhilePinned, .waitingStateChange, .busyStateChange, .bottomClearanceChange:
            break
        default:
            return false
        }
        if shouldSuppressPinnedMaintenanceForFreshIdleBoundaryUpwardIntent()
            || isPinnedTranscriptChangeSuppressionActive()
            || isUserInteractingWithScroll
            || userDetachedAutoFollow
            || !isPinnedToLiveBottom
            || isInteractionBlockerVisible
            || isRehydrateRestoreActive
        {
            return true
        }
        if reason == .transcriptChangeWhilePinned, !runInteractionSnapshot.runState.isActive {
            return scrollMetrics.distanceToBottom > max(Self.repinDistanceThreshold * 2, 96)
        }
        return false
    }

    func requestScroll(
        _ proxy: ScrollViewProxy,
        intent: AgentTranscriptScrollIntent,
        immediate: Bool = false,
        pinnedMaintenanceGeneration: UInt64? = nil
    ) {
        if intent.reason == .sessionSwitchRestore {
            scrollEngine.rehydrate.pinnedJumpTelemetrySuppressedUntil = Date().addingTimeInterval(0.20)
            #if DEBUG
                if isStressHarnessEnabled {
                    noteStressHarness("Restore jump telemetry suppression refreshed")
                }
            #endif
        }
        if isRehydrateRestoreActive, intent.reason != .sessionSwitchRestore {
            cancelPendingBottomScrollOutcomeIfUnexecuted(reason: "rehydrateSuppressed")
            debugLog("requestScroll suppressed during rehydrate", details: "intent=\(debugDescription(for: intent))")
            return
        }
        if case let .bottom(_, reason) = intent {
            beginPendingBottomScrollOutcomeIfNeeded(for: reason)
        }
        cancelPendingScrollWork()
        let capturedTabID = currentTabID
        let capturedPresentationRevision = currentTranscriptPresentationRevision
        let capturedScope = bottomRevealScope
        let outcomeGeneration = bottomScrollOutcome.generation(for: capturedTabID, source: bottomScrollOutcomeSource(for: intent.reason))
        let restoreToken = intent.reason == .sessionSwitchRestore ? rehydrateLayoutPassToken : nil
        let delay = immediate ? 0 : intent.scheduleDelay
        clearPendingDetachedSettleCaptureState()
        if smoothPinnedSendState != nil,
           intent.reason != .userSendWhilePinned,
           intent.reason != .transcriptChangeWhilePinned,
           intent.reason != .waitingStateChange,
           intent.reason != .busyStateChange,
           intent.reason != .bottomClearanceChange
        {
            interruptSmoothPinnedSend(reason: "replacedBy\(String(describing: intent.reason))")
        }
        recordScrollIntent(intent.reason)

        let isActiveStreamingSessionSwitchRestore = intent.reason == .sessionSwitchRestore
            && runInteractionSnapshot.runState.isActive
        let settleDelay = isActiveStreamingSessionSwitchRestore ? 0.01 : intent.settleDelay

        debugLog("requestScroll scheduled", details: "intent=\(debugDescription(for: intent)) immediate=\(immediate) delay=\(delay)")
        programmaticScrollGate.schedule(after: delay, settleAfter: settleDelay, onSettled: {
            guard capturedTabID == agentModeVM.currentTabID, capturedScope == bottomRevealScope else {
                if bottomScrollOutcome.shouldCancelRevealOutcome(generation: outcomeGeneration, invalidated: true) {
                    cancelPendingBottomScrollOutcome(reason: "bottomScopeChanged")
                }
                cancelBottomRevealRestore(token: restoreToken, tabID: capturedTabID)
                return
            }
            debugLog("requestScroll settled", details: "intent=\(debugDescription(for: intent))")
            if case let .bottom(_, settleReason) = intent {
                let bottomSettleAt = Date()
                lastBottomSettleAt = bottomSettleAt
                if AgentTranscriptPinnedBottomProtectionPolicy.shouldArmOnBottomSettle(
                    runtime: scrollRuntimeState,
                    nearBottomThreshold: Self.pinnedBottomProtectionNearBottomThreshold
                ) {
                    armPinnedBottomProtection(now: bottomSettleAt)
                } else {
                    clearPinnedBottomProtection()
                }
                #if DEBUG
                    stressTelemetryState.lastSettledBottomReason = String(describing: settleReason)
                    if isStressHarnessEnabled {
                        noteStressHarness("Bottom settle: reason=\(settleReason) distance=\(Int(scrollMetrics.distanceToBottom)) nearBottom=\(isNearBottom) pinned=\(isPinnedToLiveBottom) smoothActive=\(smoothPinnedSendState != nil)")
                    }
                #endif
                if let smoothPinnedSendState {
                    switch smoothPinnedSendState.phase {
                    case .preservingBottomBeforeAnimation:
                        if isNearBottom {
                            _ = finishSmoothPinnedSendWithoutAnimation(reason: "bottomPreservedAfterStabilization")
                        } else {
                            flushDeferredPinnedCorrectionAfterSmoothSendIfNeeded(proxy: proxy)
                            scheduleStagedSmoothPinnedSendLaunchIfNeeded(proxy: proxy)
                            #if DEBUG
                                if isStressHarnessEnabled, self.smoothPinnedSendState != nil {
                                    noteStressHarness("Smooth send still stabilizing after bottom settle: reason=\(settleReason) distance=\(Int(scrollMetrics.distanceToBottom)) nearBottom=\(isNearBottom)")
                                }
                            #endif
                        }
                    case .animatingToBottom:
                        let didCompleteSmoothSend = completeSmoothPinnedSendIfNeeded(settleReason: settleReason)
                        #if DEBUG
                            if isStressHarnessEnabled, !didCompleteSmoothSend, self.smoothPinnedSendState != nil {
                                noteStressHarness("Smooth send still active after bottom settle: reason=\(settleReason) distance=\(Int(scrollMetrics.distanceToBottom)) nearBottom=\(isNearBottom)")
                            }
                        #endif
                        if didCompleteSmoothSend || self.smoothPinnedSendState != nil {
                            flushDeferredPinnedCorrectionAfterSmoothSendIfNeeded(proxy: proxy)
                        }
                    }
                }
                if isPinnedToLiveBottom,
                   !userDetachedAutoFollow,
                   !isInteractionBlockerVisible,
                   !isUserInteractingWithScroll,
                   !isRehydrateRestoreActive,
                   isPinnedMaintenanceReason(settleReason),
                   scrollMetrics.distanceToBottom > Self.scrollToBottomSuccessDistanceThreshold
                {
                    if settleReason != .bottomClearanceChange {
                        requestPinnedLiveBottom(proxy: proxy, source: .bottomClearanceChange)
                    }
                }
                resolvePendingBottomScrollOutcomeOnSettled(for: settleReason)
            }
            recordRehydrateLayoutSampleAfterProgrammaticSettle()
            // Lazy history can revise the tail position after the first scroll settles.
            if continueRehydrateRestoreIfNeeded(proxy: proxy, source: .settled) {
                return
            }
            finishRehydrateRestoreIfSettled()
        }, deferredAction: { finish in
            debugLog("requestScroll executing", details: "intent=\(debugDescription(for: intent)) capturedTab=\(debugShortID(capturedTabID)) capturedRev=\(capturedPresentationRevision)")
            guard capturedTabID == agentModeVM.currentTabID, capturedScope == bottomRevealScope else {
                programmaticScrollGate.cancel()
                cancelBottomRevealRestore(token: restoreToken, tabID: capturedTabID)
                cancelPendingBottomScrollOutcomeIfUnexecuted(reason: "tabMismatch")
                debugLog("requestScroll aborted tab mismatch", details: "intent=\(debugDescription(for: intent)) capturedTab=\(debugShortID(capturedTabID)) currentTab=\(debugCurrentTabLabel)")
                return
            }
            guard capturedPresentationRevision == currentTranscriptPresentationRevision
                || intent.allowsRevisionMismatch
            else {
                finish()
                cancelPendingBottomScrollOutcomeIfUnexecuted(reason: "revisionGate")
                debugLog("requestScroll aborted revision gate", details: "intent=\(debugDescription(for: intent)) capturedRev=\(capturedPresentationRevision) currentRev=\(currentTranscriptPresentationRevision)")
                return
            }
            if let pinnedMaintenanceGeneration,
               pinnedMaintenanceGeneration != self.pinnedMaintenanceGeneration
            {
                finish()
                cancelPendingBottomScrollOutcomeIfUnexecuted(reason: "pinnedMaintenanceGeneration")
                debugLog("requestScroll aborted pinned maintenance generation", details: "intent=\(debugDescription(for: intent)) requested=\(pinnedMaintenanceGeneration) current=\(self.pinnedMaintenanceGeneration)")
                return
            }
            if shouldAbortPinnedMaintenanceScrollExecution(intent) {
                finish()
                cancelPendingBottomScrollOutcomeIfUnexecuted(reason: "stalePinnedMaintenance")
                debugLog("requestScroll aborted stale pinned maintenance", details: "intent=\(debugDescription(for: intent)) distance=\(Int(scrollMetrics.distanceToBottom)) interacting=\(isUserInteractingWithScroll) detached=\(userDetachedAutoFollow) suppression=\(isPinnedTranscriptChangeSuppressionActive())")
                return
            }
            if shouldAbortCompetingPinnedMaintenanceDuringExplicitBottomOutcome(intent.reason) {
                finish()
                debugLog(
                    "requestScroll aborted competing pinned maintenance during explicit bottom outcome",
                    details: "intent=\(debugDescription(for: intent)) distance=\(Int(scrollMetrics.distanceToBottom))"
                )
                return
            }
            let driver = SwiftUITranscriptScrollDriver(proxy: proxy)
            let place = {
                _ = markPendingBottomScrollOutcomeExecutedIfNeeded(for: intent.reason)
                #if DEBUG
                    recordStressSnapBackIfNeeded(intent)
                #endif
                perform(intent, with: driver)
            }
            // Keep mounted pinned maintenance off the reveal path. A streaming restore still
            // needs a tail layout witness: the lazy stack can revise its initial bottom offset
            // after the first scroll. Streaming retargets keep the same reveal deadline.
            let isActiveStreamingSessionSwitchRestore = intent.reason == .sessionSwitchRestore
                && runInteractionSnapshot.runState.isActive
            let canSkipBottomRevealForLivePinnedBottom = isPinnedMaintenanceReason(intent.reason)
                && (isNearBottom || runInteractionSnapshot.runState.isActive)
                && scrollMetrics.viewportHeight > 0
                && pendingBottomReveal == nil
            // The older container cannot cancel a pending reveal on scroll-phase changes.
            if #available(macOS 15.0, *), !canSkipBottomRevealForLivePinnedBottom,
               transcriptSnapshot.panePresentation == .transcript,
               let entry = transcriptSnapshot.renderEntries?.entries.last
            {
                pendingBottomReveal = PendingBottomReveal(
                    request: .init(
                        scope: capturedScope, entryID: entry.id,
                        revisionFence: .init(revision: capturedPresentationRevision, allowsRevisionMismatch: intent.allowsRevisionMismatch)
                    ),
                    restoreToken: restoreToken,
                    outcomeGeneration: outcomeGeneration,
                    move: { driver.revealBottomEntry(id: $0, animated: intent.isAnimated) },
                    place: place, correct: { driver.scrollToBottom(animated: false) }, finish: finish
                )
            } else {
                if isActiveStreamingSessionSwitchRestore,
                   transcriptSnapshot.panePresentation == .transcript,
                   let entry = transcriptSnapshot.renderEntries?.entries.last
                {
                    driver.revealBottomEntry(id: bottomRevealScrollID(for: entry), animated: intent.isAnimated)
                }
                place()
                finish()
            }
        })
    }

    /// Executes a resolved scroll intent through the container's scroll driver.
    /// Every programmatic transcript scroll funnels through here.
    func perform(_ intent: AgentTranscriptScrollIntent, with driver: some TranscriptScrollDriver) {
        switch intent {
        case let .bottom(animated, _):
            driver.scrollToBottom(animated: animated)
        }
    }

    func cancelPendingScrollWork(invalidatingReveal: Bool = false) {
        let generation = pendingBottomReveal?.outcomeGeneration
        pendingBottomReveal = nil
        if bottomScrollOutcome.shouldCancelRevealOutcome(generation: generation, invalidated: invalidatingReveal) {
            cancelPendingBottomScrollOutcome(reason: "bottomRevealCancelled")
        }
        debugLog("cancelPendingScrollWork")
        programmaticScrollGate.cancel()
    }

    func cancelAllScheduledScrollWork() {
        pendingBottomReveal = nil
        debugLog("cancelAllScheduledScrollWork")
        scrollEngine.cancelScheduledWork()
        #if DEBUG
            assertScrollStateInvariants()
        #endif
    }

    var transcriptNavigation: AgentTranscriptRenderEntries.Navigation {
        guard transcriptSnapshot.panePresentation == .transcript else { return .init() }
        return transcriptSnapshot.renderEntries?.navigation ?? .init()
    }

    var navigableResponseBlockIDs: [String] {
        transcriptNavigation.responseIDs
    }

    var hasExpandableToolContent: Bool {
        transcriptNavigation.hasExpandableTools
    }

    var resolvedNavigationResponseIndex: Int {
        if transcriptTabPool.activeInstance != nil {
            return transcriptTabPool.currentResponseIndex(for: transcriptNavigation.responseIDs)
        }
        return AgentTranscriptHistoryNavigationPolicy.resolvedNavigationResponseIndex(
            navigation: transcriptNavigation, state: scrollEngine.historyPrepend, currentTabID: currentTabID,
            isNearBottom: isNearBottom, isPinnedToLiveBottom: isPinnedToLiveBottom, visibleMinY: scrollMetrics.visibleMinY
        )
    }

    func handleTopButtonTap(proxy: ScrollViewProxy) {
        invalidatePinnedMaintenance(.detached)
        cancelPendingScrollWork()
        scrollEngine.historyPrepend.pendingAnchor = nil
        detachFromLiveBottom(markUserDetached: true)
        if hasCollapsedHistoryRangeBlock { expandTranscriptWindowIfNeeded(preservingTopAnchor: true) }
        if shouldShowStreamingHistoryIndicator { revealCompressedHistoryIfNeeded(userInitiated: true, preservingTopAnchor: true) }
        scrollEngine.historyPrepend.navigationTabID = currentTabID
        scrollEngine.historyPrepend.navigationResponseID = navigableResponseBlockIDs.first
        if #available(macOS 15.0, *) {
            scrollEngine.contentOffsetCommandSubject.send(0)
        } else {
            withAnimation(.easeInOut(duration: 0.22)) { proxy.scrollTo("topSentinel", anchor: .top) }
        }
        syncScrollOverlayButtons()
    }

    func handleHopToPreviousResponseTap(proxy: ScrollViewProxy) {
        let responseIDs = navigableResponseBlockIDs
        guard !responseIDs.isEmpty else { return }
        let currentIndex = resolvedNavigationResponseIndex
        if currentIndex == 0, hasLoadableOlderHistory {
            loadOlderHistoryPreservingAnchor()
            return
        }
        hopToResponse(at: max(0, currentIndex - 1), in: responseIDs, proxy: proxy)
    }

    func handleHopToNextResponseTap(proxy: ScrollViewProxy) {
        let responseIDs = navigableResponseBlockIDs
        guard !responseIDs.isEmpty else { return }
        let currentIndex = resolvedNavigationResponseIndex
        if currentIndex >= responseIDs.count - 1 {
            handleBottomButtonTap(proxy: proxy)
            return
        }
        hopToResponse(at: min(responseIDs.count - 1, currentIndex + 1), in: responseIDs, proxy: proxy)
    }

    private func hopToResponse(at index: Int, in responseIDs: [String], proxy: ScrollViewProxy) {
        guard responseIDs.indices.contains(index) else { return }
        invalidatePinnedMaintenance(.detached)
        cancelPendingScrollWork()
        scrollEngine.historyPrepend.pendingAnchor = nil
        detachFromLiveBottom(markUserDetached: true)
        scrollEngine.historyPrepend.navigationTabID = currentTabID
        scrollEngine.historyPrepend.navigationResponseID = responseIDs[index]
        withAnimation(.easeInOut(duration: 0.22)) { proxy.scrollTo(responseIDs[index], anchor: .top) }
        syncScrollOverlayButtons()
    }

    func handleToggleFoldAllToolsTap() {
        guard let tabID = transcriptDisclosureTabID, tabID == currentTabID else { return }
        let expand = hasFoldedTranscriptContent
        if expand, hasLoadableOlderHistory, !isPinnedToLiveBottom {
            prepareHistoryPrepend(revealsArchivedHistory: shouldShowStreamingHistoryIndicator, expandsExistingRows: true)
        }
        transcriptUI.disclosures.setAllToolDisclosures(
            expanded: expand, workspaceID: transcriptDisclosureWorkspaceID, tabID: tabID
        )
        if expand {
            if hasCollapsedHistoryRangeBlock { expandTranscriptWindowIfNeeded(preservingTopAnchor: true) }
            if shouldShowStreamingHistoryIndicator {
                revealCompressedHistoryIfNeeded(userInitiated: true, preservingTopAnchor: true)
            }
        }
        syncScrollOverlayButtons()
    }

    func handleBottomButtonTap(proxy: ScrollViewProxy) {
        scrollEngine.historyPrepend.pendingAnchor = nil
        scrollEngine.historyPrepend.navigationTabID = currentTabID
        scrollEngine.historyPrepend.navigationResponseID = nil
        invalidatePinnedMaintenance(.explicitBottomAction)
        cancelPendingBottomScrollOutcome(reason: "explicitBottomTapReplaced")
        pinToLiveBottom()
        beginRepinGrace(reason: .bottomButtonTap)
        requestScroll(proxy, intent: .bottom(animated: true, reason: .bottomButtonTap), immediate: true)
        syncScrollOverlayButtons()
    }

    func handleScrollViewResetButtonTap(proxy: ScrollViewProxy) {
        debugLog("manualScrollViewReset")
        invalidatePinnedMaintenance(.explicitBottomAction)
        cancelAllScheduledScrollWork()
        cancelScrollResponsivenessObservations()
        clearPinnedTranscriptChangeSuppression()
        clearPinnedIdleTransitionManualDetach()
        clearManualDetachOverride()
        resetPinnedBottomRequestState()
        hasUserInteractedWithScroll = false
        isUserInteractingWithScroll = false
        repinGraceState = nil
        lastTranscriptChangePinnedMaintenanceRevision = nil
        _ = applyScrollMetrics(AgentTranscriptScrollMetrics())
        legacyIsNearBottom = false
        interruptSmoothPinnedSend(reason: "manualScrollViewReset")
        transcriptScrollResetRevision &+= 1
        scrollEngine.rehydrate.coldRestoreStartedAt = nil
        clearLiveTranscriptViewportCaptureState(shouldResetDetachedRebaseTracking: true)
        applyStoredTranscriptViewportState(for: currentTabID)
        armRehydrateRestore(for: currentTabID, alreadyResetScrollView: true)
        _ = advanceRehydrateRestoreIfNeeded(proxy: proxy)
        #if DEBUG
            assertScrollStateInvariants()
        #endif
    }

    private func prepareHistoryPrepend(revealsArchivedHistory: Bool, expandsExistingRows: Bool = false) {
        if let pending = AgentTranscriptHistoryNavigationPolicy.makePendingPrependAnchor(
            tabID: currentTabID,
            blocks: visibleTranscriptBlocks,
            metrics: scrollMetrics,
            revealsArchivedHistory: revealsArchivedHistory,
            expandsExistingRows: expandsExistingRows
        ) {
            scrollEngine.historyPrepend.pendingAnchor = pending
            invalidatePinnedMaintenance(.detached)
            cancelPendingScrollWork()
            detachFromLiveBottom(markUserDetached: true)
        }
        scrollEngine.historyPrepend.isArmedForTopAutoLoad = false
    }

    func loadOlderHistoryPreservingAnchor() {
        guard hasLoadableOlderHistory else { return }
        if transcriptTabPool.activeInstance != nil {
            guard let tabID = currentTabID, agentModeVM.currentTabID == tabID,
                  let document = transcriptTabPool.activeHistory(
                      tabID: tabID,
                      identity: .init(
                          scope: transcriptSnapshot.paneTarget.scope,
                          sessionID: agentModeVM.sessions[tabID]?.activeAgentSessionID
                      )
                  ) else { return }
            document.prepareHistoryPrepend()
        } else {
            prepareHistoryPrepend(revealsArchivedHistory: !hasCollapsedHistoryRangeBlock)
        }
        if hasCollapsedHistoryRangeBlock {
            expandTranscriptWindowIfNeeded(preservingTopAnchor: true)
        } else if shouldShowStreamingHistoryIndicator {
            revealCompressedHistoryIfNeeded(userInitiated: true, preservingTopAnchor: true)
        }
    }

    func maybeAutoLoadOlderHistoryAtTop(metrics: AgentTranscriptScrollMetrics) {
        let canAutoLoad = transcriptSnapshot.panePresentation == .transcript
            && !isRehydrateRestoreActive
            && !programmaticScrollGate.isInFlight
            && !isInteractionBlockerVisible
        let scrollingUp = activeUserScrollSession?.latestIntent == .towardHistory
        if AgentTranscriptHistoryNavigationPolicy.evaluateTopAutoLoad(
            state: &scrollEngine.historyPrepend,
            metrics: metrics,
            isTranscriptVisible: canAutoLoad,
            hasLoadableOlderHistory: hasLoadableOlderHistory,
            isScrollingTowardHistory: scrollingUp
        ) {
            loadOlderHistoryPreservingAnchor()
        }
    }

    func settlePendingHistoryPrependIfNeeded(metrics: AgentTranscriptScrollMetrics, proxy: ScrollViewProxy) {
        guard scrollEngine.historyPrepend.pendingAnchor != nil else { return }
        let supportsOffsets = if #available(macOS 15.0, *) { true } else { false }
        guard let correction = AgentTranscriptHistoryNavigationPolicy.settlePendingPrepend(
            state: &scrollEngine.historyPrepend,
            currentTabID: currentTabID, metrics: metrics,
            presentation: transcriptPresentation, supportsOffsets: supportsOffsets
        ) else { return }
        switch correction {
        case let .offset(y):
            scrollEngine.contentOffsetCommandSubject.send(y)
        case let .anchor(blockID):
            var txn = Transaction(animation: nil)
            txn.disablesAnimations = true
            withTransaction(txn) { proxy.scrollTo(blockID, anchor: .top) }
        }
    }

    func revealCompressedHistoryIfNeeded(userInitiated: Bool = false, preservingTopAnchor: Bool = false) {
        guard userInitiated, canRevealCompressedHistory, !usesCompressedHistory else { return }
        if preservingTopAnchor { pendingCompressionRestoreStrategy = nil } else { prepareCompressionTransition(targetShowCompressedHistory: true) }
        showCompressedHistory = true
        if let currentTabID { agentModeVM.setCompressedHistoryVisibility(tabID: currentTabID, isRevealed: true) }
    }

    func expandTranscriptWindowIfNeeded(preservingTopAnchor: Bool = false) {
        guard !isTranscriptWindowExpanded else { return }
        if preservingTopAnchor { pendingCompressionRestoreStrategy = nil } else { prepareCompressionTransition(targetShowCompressedHistory: showCompressedHistory) }
        isTranscriptWindowExpanded = true
        if let currentTabID { agentModeVM.setTranscriptWindowExpanded(tabID: currentTabID, isExpanded: true) }
    }

    func handleDetachedPresentationRevisionChange(
        proxy: ScrollViewProxy,
        presentationRevision: Int,
        reason: AgentTranscriptScrollReason
    ) -> Bool {
        if scrollMetrics.distanceToBottom <= Self.repinDistanceThreshold,
           !isManualDetachOverrideActive()
        {
            pinToLiveBottom()
            requestScroll(proxy, intent: .bottom(animated: false, reason: .nearBottomReengaged), immediate: true)
            return true
        }
        return false
    }

    func prepareCompressionTransition(targetShowCompressedHistory: Bool) {
        guard isPinnedToLiveBottom else {
            pendingCompressionRestoreStrategy = nil
            return
        }
        pendingCompressionRestoreStrategy = .preserveBottom
    }

    func applyPendingCompressionStrategy(proxy: ScrollViewProxy) {
        guard !isRehydrateRestoreActive else {
            debugLog("applyPendingCompressionStrategy deferred for rehydrate")
            return
        }
        guard !isUserInteractingWithScroll else {
            debugLog("applyPendingCompressionStrategy deferred for user interaction")
            return
        }
        guard pendingCompressionRestoreStrategy != nil else { return }
        debugLog("applyPendingCompressionStrategy", details: "strategy=preserveBottom")
        requestScroll(proxy, intent: .bottom(animated: false, reason: .historyCompressionTransition), immediate: true)
        pendingCompressionRestoreStrategy = nil
        clearTransientChatChangeMarkerSoon()
    }

    @available(macOS 15.0, *)
    func scrollMetrics(from geometry: ScrollGeometry) -> AgentTranscriptScrollMetrics {
        AgentTranscriptScrollMetrics(
            distanceToBottom: max(0, geometry.contentSize.height - geometry.visibleRect.maxY),
            visibleMinY: geometry.visibleRect.minY,
            contentHeight: geometry.contentSize.height,
            viewportHeight: geometry.visibleRect.height
        )
    }

    func currentRehydrateLayoutKey(
        tabID: UUID? = nil,
        presentationRevision: Int? = nil,
        layoutPassToken: UInt64? = nil
    ) -> AgentTranscriptRehydrateRetryKey? {
        let resolvedTabID = tabID ?? currentTabID
        guard let resolvedTabID else { return nil }
        return AgentTranscriptRehydrateRetryKey(
            tabID: resolvedTabID,
            presentationRevision: presentationRevision ?? currentTranscriptPresentationRevision,
            layoutPassToken: layoutPassToken ?? rehydrateLayoutPassToken
        )
    }

    func recordCurrentRehydrateLayoutSample() {
        let tabID: UUID
        let presentationRevision: Int
        switch rehydrateRestorePhase {
        case let .awaitingLayout(phaseTabID, phaseRevision, _),
             let .driving(phaseTabID, phaseRevision, _):
            tabID = phaseTabID
            presentationRevision = phaseRevision
        case .idle, .awaitingHydration:
            return
        }
        guard tabID == currentTabID,
              presentationRevision == currentTranscriptPresentationRevision,
              let key = currentRehydrateLayoutKey(
                  tabID: tabID,
                  presentationRevision: presentationRevision
              )
        else { return }
        currentRehydrateLayoutSampleKey = key
    }

    func retainOnlyCurrentRehydrateLayoutSample(
        tabID: UUID,
        presentationRevision: Int
    ) {
        let currentKey = currentRehydrateLayoutKey(
            tabID: tabID,
            presentationRevision: presentationRevision
        )
        if currentRehydrateLayoutSampleKey != currentKey {
            currentRehydrateLayoutSampleKey = nil
        }
    }

    func recordRehydrateLayoutSampleIfNeeded(metrics: AgentTranscriptScrollMetrics) {
        guard isRehydrateRestoreActive else { return }
        guard AgentTranscriptRehydrateRestoreLayoutPolicy.hasValidLayoutSample(metrics) else {
            currentRehydrateLayoutSampleKey = nil
            return
        }
        recordCurrentRehydrateLayoutSample()
    }

    func recordRehydrateLayoutSampleAfterProgrammaticSettle() {
        guard isRehydrateRestoreActive else { return }
        // Legacy scroll views have no geometry callback. Modern views can
        // already be at the bottom and emit no change after the final move,
        // but a timer alone must not certify the default zero-sized viewport.
        if #available(macOS 15.0, *), !AgentTranscriptRehydrateRestoreLayoutPolicy.hasValidLayoutSample(scrollMetrics) {
            cancelRehydrateRestore()
            return
        }
        recordCurrentRehydrateLayoutSample()
    }

    func canCompleteLiveBottomRehydrateRestore(
        tabID: UUID,
        presentationRevision: Int
    ) -> Bool {
        AgentTranscriptRehydrateRestoreLayoutPolicy.canCompleteLiveBottomRestore(
            currentLayoutSampleKey: currentRehydrateLayoutSampleKey,
            tabID: tabID,
            presentationRevision: presentationRevision,
            layoutPassToken: rehydrateLayoutPassToken,
            isNearBottom: isNearBottom
        )
    }

    @discardableResult
    func applyScrollMetrics(_ newMetrics: AgentTranscriptScrollMetrics) -> AgentTranscriptScrollMetrics {
        let previousMetrics = scrollEngine.scrollMetrics
        scrollEngine.scrollMetrics = newMetrics
        if #available(macOS 15.0, *) {
            // Only write to @State when the thresholded value actually changes.
            // Reading bottomAffordance is cheap (no invalidation), but calling
            // the mutating update() through the computed-property setter would
            // write back to @State on every frame even when the value is unchanged.
            let nextIsNearBottom = newMetrics.distanceToBottom <= Self.scrollButtonVisibilityThreshold
            if nextIsNearBottom != bottomAffordance.isNearBottom {
                bottomAffordance.isNearBottom = nextIsNearBottom
                #if DEBUG
                    assertScrollStateInvariants(caller: #function)
                #endif
            }
        }
        return previousMetrics
    }

    func clearTransientChatChangeMarkerSoon() {
        DispatchQueue.main.async {
            didChatChange = false
        }
    }

    func beginRepinGrace(reason: AgentTranscriptScrollReason) {
        repinGraceState = RepinGraceState(
            presentationRevision: currentTranscriptPresentationRevision,
            reason: reason,
            activatedAt: Date()
        )
    }

    func isRepinGraceActive() -> Bool {
        guard let repinGraceState else { return false }
        if Date().timeIntervalSince(repinGraceState.activatedAt) > Self.repinGraceDuration {
            self.repinGraceState = nil
            return false
        }
        return true
    }

    func shouldSuppressRepinGraceDetach(newMetrics: AgentTranscriptScrollMetrics) -> Bool {
        guard isRepinGraceActive() else { return false }
        guard isPinnedToLiveBottom else { return false }
        return newMetrics.distanceToBottom <= Self.repinDistanceThreshold
    }

    @available(macOS 15.0, *)
    func userScrollPhase(from phase: ScrollPhase) -> AgentTranscriptUserScrollPhase {
        switch phase {
        case .idle:
            return .idle
        case .tracking:
            return .tracking
        case .interacting:
            return .interacting
        case .decelerating:
            return .decelerating
        case .animating:
            return .animating
        @unknown default:
            return .idle
        }
    }

    func beginUserScrollInteractionIfNeeded(
        proxy: ScrollViewProxy,
        phase: AgentTranscriptUserScrollPhase,
        metrics: AgentTranscriptScrollMetrics
    ) {
        _ = proxy
        guard phase != .idle, phase != .animating else { return }
        guard supportsAutoScroll,
              !isInteractionBlockerVisible
        else {
            return
        }

        if programmaticScrollGate.isInFlight {
            cancelPendingScrollWork()
        }
        scrollEngine.historyPrepend.userMoved()
        if smoothPinnedSendState != nil {
            interruptSmoothPinnedSend(reason: "userScrollInteraction")
        }
        if isRehydrateRestoreActive {
            cancelRehydrateRestore()
        }
        invalidatePinnedMaintenance(.userInteractionBegan)
        cancelPendingBottomScrollOutcome(reason: "userScrollBegan")

        let now = Date()
        isUserInteractingWithScroll = true
        hasUserInteractedWithScroll = true
        if activeUserScrollSession == nil {
            lastCompletedUserScrollSession = nil
            activeUserScrollSession = AgentTranscriptUserScrollSession(
                startedAt: now,
                baselineMetrics: metrics,
                latestMetrics: metrics,
                latestIntent: .unknown,
                lastIntentAt: nil,
                observedProgress: false
            )
            #if DEBUG
                if isStressHarnessEnabled {
                    stressTelemetryState.manualScrollGestureCount += 1
                    stressTelemetryState.lastManualScrollOutcome = "pending"
                    noteStressHarness(
                        "User scroll session began: phase=\(phase.rawValue) distance=\(Int(metrics.distanceToBottom)) pinned=\(isPinnedToLiveBottom) detached=\(userDetachedAutoFollow)"
                    )
                    publishStressTelemetrySnapshot()
                }
            #endif
        } else {
            activeUserScrollSession?.latestMetrics = metrics
        }
        cancelInvalidPendingBottomScrollOutcome(reason: "userScrollBegan")
    }

    func recordUserScrollProgressIfNeeded(
        oldMetrics: AgentTranscriptScrollMetrics,
        newMetrics: AgentTranscriptScrollMetrics
    ) {
        guard var session = activeUserScrollSession else { return }
        let distanceDelta = AgentTranscriptScrollProgressPolicy.effectiveDistanceDeltaForManualScroll(
            oldMetrics: oldMetrics,
            newMetrics: newMetrics,
            layoutMutationThreshold: 1
        )
        let visibleMinYDelta = newMetrics.visibleMinY - oldMetrics.visibleMinY
        // Viewport-origin movement is always manual scroll progress. Distance-to-bottom
        // is accepted only when content/viewport size is stable, because markdown/TextKit
        // relayout mutates contentHeight and therefore raw distanceToBottom.
        let observedMotion = abs(visibleMinYDelta) >= 1 || abs(distanceDelta) >= 1
        guard observedMotion else { return }

        session.latestMetrics = newMetrics
        session.observedProgress = true

        let frameDirection: DetachedManualScrollDirection = if isPinnedToLiveBottom, !userDetachedAutoFollow {
            AgentTranscriptUserScrollIntentResolver.resolvePinnedLiveBottomFollowIntent(
                distanceDelta: distanceDelta,
                visibleMinYDelta: visibleMinYDelta,
                distanceThreshold: Self.manualScrollProgressDistanceThreshold,
                visibleMinYThreshold: Self.manualScrollProgressVisibleMinYThreshold
            )
        } else {
            AgentTranscriptUserScrollIntentResolver.resolve(
                distanceDelta: distanceDelta,
                visibleMinYDelta: visibleMinYDelta,
                distanceThreshold: Self.manualScrollProgressDistanceThreshold,
                visibleMinYThreshold: Self.manualScrollProgressVisibleMinYThreshold
            )
        }
        let direction: DetachedManualScrollDirection
        if frameDirection == .unknown {
            let cumulativeVisibleMinYDelta = newMetrics.visibleMinY - session.baselineMetrics.visibleMinY
            direction = AgentTranscriptUserScrollIntentResolver.resolveFromCumulativeViewportMovement(
                visibleMinYDelta: cumulativeVisibleMinYDelta,
                visibleMinYThreshold: Self.manualScrollProgressVisibleMinYThreshold
            )
        } else {
            direction = frameDirection
        }
        if direction != .unknown {
            let now = Date()
            session.latestIntent = direction
            session.lastIntentAt = now
            noteUserScrollIntent(direction, now: now)
        }

        activeUserScrollSession = session
    }

    func finalizeUserScrollInteraction(
        proxy: ScrollViewProxy,
        finalMetrics: AgentTranscriptScrollMetrics
    ) {
        isUserInteractingWithScroll = false
        guard var session = activeUserScrollSession else { return }
        activeUserScrollSession = nil
        session.latestMetrics = finalMetrics

        let madeMeaningfulProgress = AgentTranscriptScrollProgressPolicy.hasMeaningfulManualProgress(
            direction: session.latestIntent,
            progress: makeViewportProgress(
                baselineDistanceToBottom: session.baselineMetrics.distanceToBottom,
                baselineVisibleMinY: session.baselineMetrics.visibleMinY,
                currentDistanceToBottom: finalMetrics.distanceToBottom,
                currentVisibleMinY: finalMetrics.visibleMinY
            ),
            distanceThreshold: Self.manualScrollProgressDistanceThreshold,
            visibleMinYThreshold: Self.manualScrollProgressVisibleMinYThreshold
        )
        let observedEffect = session.observedProgress || madeMeaningfulProgress
        lastCompletedUserScrollSession = AgentTranscriptCompletedUserScrollSession(
            startedAt: session.startedAt,
            endedAt: Date(),
            baselineMetrics: session.baselineMetrics,
            finalMetrics: finalMetrics,
            latestIntent: session.latestIntent,
            observedProgress: observedEffect
        )
        var outcome = observedEffect ? "effect" : "noEffect"

        if observedEffect,
           userDetachedAutoFollow,
           !isPinnedToLiveBottom,
           shouldForceRepinDetachedAtActualBottom(metrics: finalMetrics)
           || shouldRepinDetachedAfterUserScrollSession(session, finalMetrics: finalMetrics)
        {
            repinDetachedAfterUserScrollSession(proxy: proxy)
            outcome = "repinned"
        } else if observedEffect,
                  isPinnedToLiveBottom,
                  !userDetachedAutoFollow,
                  shouldDetachFromLiveBottomAfterRunBecomesIdle(
                      oldMetrics: session.baselineMetrics,
                      newMetrics: finalMetrics
                  )
        {
            detachFromLiveBottom(markUserDetached: true)
            outcome = "detached"
        } else if observedEffect,
                  isPinnedToLiveBottom,
                  !userDetachedAutoFollow,
                  !isInteractionBlockerVisible,
                  !isRehydrateRestoreActive,
                  finalMetrics.distanceToBottom > Self.scrollToBottomSuccessDistanceThreshold
        {
            requestPinnedLiveBottom(proxy: proxy, source: .bottomClearanceChange)
            outcome = "corrected"
        }

        if !runInteractionSnapshot.runState.isActive {
            clearPinnedIdleTransitionManualDetach()
        }

        #if DEBUG
            if isStressHarnessEnabled {
                if observedEffect {
                    stressTelemetryState.manualScrollEffectCount += 1
                    switch session.latestIntent {
                    case .towardHistory:
                        stressTelemetryState.manualScrollTowardHistoryGestureCount += 1
                        stressTelemetryState.manualScrollTowardHistoryEffectCount += 1
                    case .towardLiveBottom:
                        stressTelemetryState.manualScrollTowardLiveBottomGestureCount += 1
                        stressTelemetryState.manualScrollTowardLiveBottomEffectCount += 1
                    case .unknown:
                        stressTelemetryState.manualScrollUnknownDirectionCount += 1
                    }
                }
                stressTelemetryState.lastManualScrollDirection = session.latestIntent.debugLabel
                stressTelemetryState.lastManualScrollOutcome = outcome
                noteStressHarness(
                    "User scroll session finalized: outcome=\(outcome) direction=\(session.latestIntent.debugLabel) baselineDistance=\(Int(session.baselineMetrics.distanceToBottom)) finalDistance=\(Int(finalMetrics.distanceToBottom))"
                )
                publishStressTelemetrySnapshot()
            }
        #endif
    }

    @discardableResult
    func beginSmoothPinnedSend(for userItem: AgentChatItem) -> Bool {
        guard smoothPinnedSendState == nil else { return false }
        let startedAt = Date()
        smoothPinnedSendState = SmoothPinnedSendState(
            userMessageID: userItem.id,
            originUserSequenceIndex: userItem.sequenceIndex,
            startedAt: startedAt,
            presentationRevision: currentTranscriptPresentationRevision,
            phase: .preservingBottomBeforeAnimation,
            lastLayoutMutationAt: startedAt,
            correctiveScrollCount: 0
        )
        smoothPinnedSendLaunchGate.cancel()
        #if DEBUG
            guard isStressHarnessEnabled else { return true }
            stressTelemetryState.smoothSendStartCount += 1
            noteStressHarness("Smooth send staged: user=\(debugShortID(userItem.id)) seq=\(userItem.sequenceIndex) rev=\(currentTranscriptPresentationRevision)")
            publishStressTelemetrySnapshot()
        #endif
        return true
    }

    func noteSmoothPinnedSendCorrectiveScroll() {
        guard smoothPinnedSendState != nil else { return }
        smoothPinnedSendState?.correctiveScrollCount += 1
        #if DEBUG
            guard isStressHarnessEnabled else { return }
            stressTelemetryState.smoothSendCorrectiveScrollCount += 1
            publishStressTelemetrySnapshot()
        #endif
    }

    func markSmoothPinnedSendLayoutMutation(_ reason: String) {
        guard var smoothPinnedSendState,
              smoothPinnedSendState.phase == .preservingBottomBeforeAnimation
        else {
            return
        }
        smoothPinnedSendState.lastLayoutMutationAt = Date()
        self.smoothPinnedSendState = smoothPinnedSendState
        smoothPinnedSendLaunchGate.cancel()
        #if DEBUG
            if isStressHarnessEnabled {
                noteStressHarness("Smooth send restabilized: reason=\(reason) distance=\(Int(scrollMetrics.distanceToBottom))")
                publishStressTelemetrySnapshot()
            }
        #endif
    }

    @discardableResult
    func finishSmoothPinnedSendWithoutAnimation(reason: String) -> Bool {
        guard let smoothPinnedSendState else { return false }
        let durationMS = max(0, Date().timeIntervalSince(smoothPinnedSendState.startedAt) * 1000)
        let completionAt = Date()
        self.smoothPinnedSendState = nil
        if AgentTranscriptPinnedBottomProtectionPolicy.shouldRemainActiveAfterSmoothSendCompletion(
            runtime: scrollRuntimeState
        ) {
            armPinnedBottomProtection(now: completionAt)
        } else {
            clearPinnedBottomProtection()
        }
        smoothPinnedSendLaunchGate.cancel()
        bottomClearanceSuppressionUntil = completionAt.addingTimeInterval(0.20)
        #if DEBUG
            guard isStressHarnessEnabled else { return true }
            stressTelemetryState.smoothSendCompletionCount += 1
            stressTelemetryState.smoothSendFinishedWithoutAnimationCount += 1
            noteStressHarness("Smooth send finished without animation: reason=\(reason) durationMS=\(Int(durationMS)) distance=\(Int(scrollMetrics.distanceToBottom)) protectionActive=\(isPinnedBottomProtectionActive(now: completionAt))")
            stressTelemetryState.lastSmoothSendSettleDurationMS = durationMS
            stressTelemetryState.maxSmoothSendSettleDurationMS = max(
                stressTelemetryState.maxSmoothSendSettleDurationMS,
                durationMS
            )
            publishStressTelemetrySnapshot()
        #endif
        return true
    }

    func scheduleStagedSmoothPinnedSendLaunchIfNeeded(proxy: ScrollViewProxy) {
        guard let smoothPinnedSendState,
              smoothPinnedSendState.phase == .preservingBottomBeforeAnimation
        else {
            return
        }
        smoothPinnedSendLaunchGate.schedule(after: Self.stagedSmoothSendStabilizationDelay) {
            launchStagedSmoothPinnedSendIfStable(proxy: proxy)
        }
    }

    func launchStagedSmoothPinnedSendIfStable(proxy: ScrollViewProxy) {
        guard var smoothPinnedSendState,
              smoothPinnedSendState.phase == .preservingBottomBeforeAnimation
        else {
            return
        }
        if Date().timeIntervalSince(smoothPinnedSendState.startedAt) > Self.smoothPinnedSendMaxDuration {
            interruptSmoothPinnedSend(reason: "timedOut")
            return
        }
        guard currentTabID != nil,
              isPinnedToLiveBottom,
              !userDetachedAutoFollow,
              !isInteractionBlockerVisible,
              !isUserInteractingWithScroll,
              !isRehydrateRestoreActive
        else {
            return
        }
        let stillStabilizing = pendingCompressionRestoreStrategy != nil
            || programmaticScrollGate.isInFlight
            || pendingPinnedBottomSource != nil
            || deferredPinnedCorrectionAfterSmoothSend != nil
            || Date().timeIntervalSince(smoothPinnedSendState.lastLayoutMutationAt) < Self.stagedSmoothSendStabilizationDelay
        if stillStabilizing {
            scheduleStagedSmoothPinnedSendLaunchIfNeeded(proxy: proxy)
            return
        }
        if isNearBottom {
            _ = finishSmoothPinnedSendWithoutAnimation(reason: "alreadyNearBottomAfterStabilization")
            return
        }
        if scrollMetrics.distanceToBottom <= Self.stagedSmoothSendMinimumAnimationDistance {
            requestPinnedLiveBottom(proxy: proxy, source: .transcriptChangeWhilePinned)
            scheduleStagedSmoothPinnedSendLaunchIfNeeded(proxy: proxy)
            return
        }
        smoothPinnedSendState.phase = .animatingToBottom
        self.smoothPinnedSendState = smoothPinnedSendState
        notePinnedBottomRequest()
        #if DEBUG
            if isStressHarnessEnabled {
                noteStressHarness("Smooth send animation launched after stabilization: distance=\(Int(scrollMetrics.distanceToBottom))")
            }
        #endif
        requestScroll(
            proxy,
            intent: .bottom(animated: true, reason: .userSendWhilePinned),
            immediate: true
        )
    }

    @discardableResult
    func completeSmoothPinnedSendIfNeeded(settleReason: AgentTranscriptScrollReason? = nil) -> Bool {
        guard let smoothPinnedSendState else {
            logSmoothPinnedSendCompletionFailure(reason: settleReason, outcome: "noState")
            return false
        }
        guard smoothPinnedSendState.phase == .animatingToBottom else {
            return false
        }
        guard currentTabID != nil else {
            self.smoothPinnedSendState = nil
            smoothPinnedSendLaunchGate.cancel()
            logSmoothPinnedSendCompletionFailure(reason: settleReason, outcome: "noCurrentTab")
            return false
        }
        guard Date().timeIntervalSince(smoothPinnedSendState.startedAt) <= Self.smoothPinnedSendMaxDuration else {
            logSmoothPinnedSendCompletionFailure(reason: settleReason, outcome: "timedOut")
            interruptSmoothPinnedSend(reason: "timedOut")
            return false
        }
        guard !isRehydrateRestoreActive else {
            logSmoothPinnedSendCompletionFailure(reason: settleReason, outcome: "rehydrateActive")
            return false
        }
        guard !isUserInteractingWithScroll else {
            logSmoothPinnedSendCompletionFailure(reason: settleReason, outcome: "userInteracting")
            return false
        }
        guard isPinnedToLiveBottom else {
            logSmoothPinnedSendCompletionFailure(reason: settleReason, outcome: "notPinned")
            return false
        }
        guard isNearBottom else {
            logSmoothPinnedSendCompletionFailure(reason: settleReason, outcome: "notNearBottom")
            return false
        }
        let durationMS = max(0, Date().timeIntervalSince(smoothPinnedSendState.startedAt) * 1000)
        self.smoothPinnedSendState = nil
        smoothPinnedSendLaunchGate.cancel()
        bottomClearanceSuppressionUntil = Date().addingTimeInterval(0.20)
        #if DEBUG
            guard isStressHarnessEnabled else { return true }
            stressTelemetryState.smoothSendCompletionCount += 1
            noteStressHarness("Smooth send completed: durationMS=\(Int(durationMS)) distance=\(Int(scrollMetrics.distanceToBottom))")
            stressTelemetryState.lastSmoothSendSettleDurationMS = durationMS
            stressTelemetryState.maxSmoothSendSettleDurationMS = max(
                stressTelemetryState.maxSmoothSendSettleDurationMS,
                durationMS
            )
            publishStressTelemetrySnapshot()
        #endif
        return true
    }

    func logSmoothPinnedSendCompletionFailure(reason: AgentTranscriptScrollReason?, outcome: String) {
        #if DEBUG
            guard isStressHarnessEnabled, let reason else { return }
            noteStressHarness("Smooth send completion blocked: settleReason=\(reason) outcome=\(outcome) distance=\(Int(scrollMetrics.distanceToBottom)) nearBottom=\(isNearBottom) pinned=\(isPinnedToLiveBottom) inFlight=\(programmaticScrollGate.isInFlight)")
        #endif
    }

    func interruptSmoothPinnedSend(reason: String) {
        guard smoothPinnedSendState != nil else { return }
        smoothPinnedSendState = nil
        clearPinnedBottomProtection()
        smoothPinnedSendLaunchGate.cancel()
        #if DEBUG
            guard isStressHarnessEnabled else { return }
            let shouldCountInterruption = reason != "expired" && reason != "timedOut" && reason != "tabChange"
            if shouldCountInterruption {
                stressTelemetryState.smoothSendInterruptedCount += 1
            }
            noteStressHarness("Smooth send interrupted: reason=\(reason) distance=\(Int(scrollMetrics.distanceToBottom)) pinned=\(isPinnedToLiveBottom) inFlight=\(programmaticScrollGate.isInFlight)")
            stressTelemetryState.lastScrollIntentReason = "smoothInterrupted:\(reason)"
            publishStressTelemetrySnapshot()
        #endif
    }

    func isSmoothPinnedSendActive(for tabID: UUID?) -> Bool {
        guard let smoothPinnedSendState, tabID == currentTabID else { return false }
        guard Date().timeIntervalSince(smoothPinnedSendState.startedAt) <= Self.smoothPinnedSendMaxDuration else {
            interruptSmoothPinnedSend(reason: "expired")
            return false
        }
        guard !userDetachedAutoFollow,
              isPinnedToLiveBottom,
              !isInteractionBlockerVisible,
              !isUserInteractingWithScroll,
              !isRehydrateRestoreActive
        else {
            return false
        }
        return true
    }

    func markColdRestoreStart() {
        scrollEngine.rehydrate.coldRestoreStartedAt = Date()
        #if DEBUG
            guard isStressHarnessEnabled else { return }
            stressTelemetryState.coldRestoreStartCount += 1
            publishStressTelemetrySnapshot()
        #endif
    }

    func markColdRestoreBottomRequest(corrective: Bool) {
        #if DEBUG
            guard isStressHarnessEnabled else { return }
            stressTelemetryState.coldRestoreScrollCount += 1
            if corrective {
                stressTelemetryState.coldRestoreCorrectiveScrollCount += 1
            }
            publishStressTelemetrySnapshot()
        #endif
    }

    func markColdRestoreCompletion() {
        guard let startedAt = scrollEngine.rehydrate.coldRestoreStartedAt else { return }
        let durationMS = max(0, Date().timeIntervalSince(startedAt) * 1000)
        scrollEngine.rehydrate.coldRestoreStartedAt = nil
        scrollEngine.rehydrate.scrollResponsivenessSuppressedUntil = Date().addingTimeInterval(Self.restoreScrollResponsivenessSuppressionDuration)
        #if DEBUG
            guard isStressHarnessEnabled else { return }
            stressTelemetryState.coldRestoreCompletionCount += 1
            stressTelemetryState.lastColdRestoreSettleDurationMS = durationMS
            stressTelemetryState.maxColdRestoreSettleDurationMS = max(
                stressTelemetryState.maxColdRestoreSettleDurationMS,
                durationMS
            )
            publishStressTelemetrySnapshot()
        #endif
    }

    func currentFollowArmingState(for tabID: UUID) -> AgentModeViewModel.AgentTranscriptAutoFollowArmingState {
        if transcriptSnapshot.followBindingState.tabID == tabID {
            return transcriptSnapshot.followBindingState.armingState
        }
        return transcriptSnapshot.fallbackFollowArmingState
    }

    func rehydrateRestoreTarget(for tabID: UUID) -> AgentTranscriptRehydrateRestoreTarget {
        // Always restore to the bottom of the transcript when loading/switching
        // sessions. Restoring a previously-detached scroll position is
        // disorienting — the user expects to see the latest content.
        .liveBottom
    }

    func applyLocalAttachment(for target: AgentTranscriptRehydrateRestoreTarget, tabID: UUID) {
        switch target {
        case .liveBottom:
            applyTranscriptAttachmentTarget(.liveBottom, syncToSession: false)
        case .detached:
            let armingState = currentFollowArmingState(for: tabID)
            applyTranscriptAttachmentTarget(
                .detached(userInitiated: armingState == .disarmedAfterManualDetach),
                syncToSession: false
            )
            setCurrentAutoFollowArmingState(armingState)
        }
    }

    func rehydrateRestoreIntent(
        for target: AgentTranscriptRehydrateRestoreTarget,
        tabID: UUID
    ) -> AgentTranscriptScrollIntent? {
        switch target {
        case .liveBottom:
            .bottom(animated: false, reason: .sessionSwitchRestore)
        case .detached:
            .bottom(animated: false, reason: .sessionSwitchRestore)
        }
    }

    func resetActivationRepaintRemountTracking() {
        activationRepaintRemountKey = nil
        activationRepaintRemountCount = 0
    }

    func remountTranscriptForActivationRepaint(key: AgentTranscriptRehydrateRetryKey) {
        debugLog(
            "activationRepaintRemount",
            details: "tab=\(debugShortID(key.tabID)) revision=\(key.presentationRevision) count=\(activationRepaintRemountCount + 1)"
        )
        cancelAllScheduledScrollWork()
        rehydrateLayoutPassToken &+= 1
        let remountKey = AgentTranscriptRehydrateRetryKey(
            tabID: key.tabID,
            presentationRevision: key.presentationRevision,
            layoutPassToken: rehydrateLayoutPassToken
        )
        activationRepaintRemountKey = remountKey
        activationRepaintRemountCount += 1
        lastSettledRehydrateRetryKey = nil
        scrollEngine.rehydrate.settledLiveBottomRetryCount = 0
        currentRehydrateLayoutSampleKey = nil
        switch rehydrateRestorePhase {
        case let .awaitingLayout(tabID, _, target),
             let .driving(tabID, _, target):
            rehydrateRestorePhase = .awaitingHydration(tabID: tabID, target: target)
        case .idle, .awaitingHydration:
            break
        }
        clearLiveTranscriptViewportCaptureState(shouldResetDetachedRebaseTracking: false)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            transcriptScrollResetRevision &+= 1
        }
    }

    func remountTranscriptForAlreadyHydratedActivationIfNeeded() {
        let newSignal = restoreSignal
        let oldSignal = AgentTranscriptRestoreSignal(
            tabID: nil,
            bindingsHydrated: false,
            presentationRevision: newSignal.presentationRevision
        )
        if let remountKey = AgentTranscriptActivationRepaintRemountPolicy.remountKey(
            oldSignal: oldSignal,
            newSignal: newSignal,
            currentTabID: currentTabID,
            rehydratePhase: rehydrateRestorePhase,
            lastRemountKey: activationRepaintRemountKey,
            remountCount: activationRepaintRemountCount,
            layoutPassToken: rehydrateLayoutPassToken
        ) {
            remountTranscriptForActivationRepaint(key: remountKey)
        }
    }

    func armRehydrateRestore(for tabID: UUID?, alreadyResetScrollView: Bool = false) {
        debugLog("armRehydrateRestore", details: "target=\(debugShortID(tabID))")
        resetActivationRepaintRemountTracking()
        rehydrateLayoutPassToken &+= 1
        lastSettledRehydrateRetryKey = nil
        scrollEngine.rehydrate.settledLiveBottomRetryCount = 0
        currentRehydrateLayoutSampleKey = nil
        scrollEngine.rehydrate.scrollResponsivenessSuppressedUntil = nil
        cancelScrollResponsivenessObservations()
        invalidatePinnedMaintenance(.activationRestoreStarted)
        cancelAllScheduledScrollWork()
        scrollEngine.rehydrate.pinnedJumpTelemetrySuppressedUntil = Date().addingTimeInterval(0.25)
        #if DEBUG
            if isStressHarnessEnabled {
                noteStressHarness("Restore jump telemetry suppression armed at restore start")
            }
        #endif
        guard let tabID else {
            endRehydrateRestore(clearDidChatChange: true)
            return
        }
        didChatChange = true
        let target = rehydrateRestoreTarget(for: tabID)
        applyLocalAttachment(for: target, tabID: tabID)
        markColdRestoreStart()
        rehydrateRestorePhase = .awaitingHydration(tabID: tabID, target: target)
        if alreadyResetScrollView {
            let signal = restoreSignal
            if signal.tabID == tabID, signal.bindingsHydrated {
                activationRepaintRemountKey = AgentTranscriptRehydrateRetryKey(
                    tabID: tabID,
                    presentationRevision: signal.presentationRevision,
                    layoutPassToken: rehydrateLayoutPassToken
                )
                activationRepaintRemountCount = 1
            }
        } else {
            remountTranscriptForAlreadyHydratedActivationIfNeeded()
        }
        #if DEBUG
            assertScrollStateInvariants()
        #endif
    }

    func endRehydrateRestore(clearDidChatChange: Bool) {
        debugLog("endRehydrateRestore", details: "clearDidChatChange=\(clearDidChatChange)")
        rehydrateLayoutPassToken &+= 1
        lastSettledRehydrateRetryKey = nil
        scrollEngine.rehydrate.settledLiveBottomRetryCount = 0
        currentRehydrateLayoutSampleKey = nil
        scrollEngine.rehydrate.coldRestoreStartedAt = nil
        scrollEngine.rehydrate.pinnedJumpTelemetrySuppressedUntil = nil
        rehydrateRestorePhase = .idle
        #if DEBUG
            if isStressHarnessEnabled {
                noteStressHarness("Restore jump telemetry suppression ended")
            }
        #endif
        if clearDidChatChange {
            clearTransientChatChangeMarkerSoon()
        }
        #if DEBUG
            assertScrollStateInvariants()
        #endif
    }

    func cancelRehydrateRestore() {
        debugLog("cancelRehydrateRestore")
        endRehydrateRestore(clearDidChatChange: true)
        // Note: assertion is already called inside endRehydrateRestore
    }

    func scheduleAwaitingLayoutRestore(
        for tabID: UUID,
        presentationRevision: Int,
        proxy: ScrollViewProxy
    ) {
        rehydrateLayoutPassToken &+= 1
        let token = rehydrateLayoutPassToken
        Task { @MainActor in
            await Task.yield()
            if !runInteractionSnapshot.runState.isActive {
                await Task.yield()
            }
            guard token == rehydrateLayoutPassToken else { return }
            guard case let .awaitingLayout(phaseTabID, phaseRevision, target) = rehydrateRestorePhase else { return }
            guard phaseTabID == tabID else { return }
            guard runInteractionSnapshot.runState.isActive || phaseRevision == presentationRevision else { return }
            guard currentTabID == tabID else { return }
            guard isCurrentTranscriptPresentationHydrated else {
                rehydrateRestorePhase = .awaitingHydration(tabID: tabID, target: target)
                return
            }
            let effectiveRevision = currentTranscriptPresentationRevision
            rehydrateRestorePhase = .driving(tabID: tabID, presentationRevision: effectiveRevision, target: target)
            if case .liveBottom = target {
                markColdRestoreBottomRequest(corrective: false)
            }
            if let restoreIntent = rehydrateRestoreIntent(for: target, tabID: tabID) {
                requestScroll(proxy, intent: restoreIntent, immediate: true)
            } else {
                finishRehydrateRestoreIfSettled()
            }
        }
    }

    @discardableResult
    func advanceRehydrateRestoreIfNeeded(proxy: ScrollViewProxy) -> Bool {
        debugLog("advanceRehydrateRestoreIfNeeded begin")
        guard let currentTabID else {
            endRehydrateRestore(clearDidChatChange: true)
            return false
        }
        switch rehydrateRestorePhase {
        case .idle:
            debugLog("advanceRehydrateRestoreIfNeeded idle")
            return false
        case let .awaitingHydration(tabID, target):
            guard tabID == currentTabID else {
                debugLog("advanceRehydrateRestoreIfNeeded awaiting tab mismatch", details: "phaseTab=\(debugShortID(tabID)) currentTab=\(debugCurrentTabLabel)")
                endRehydrateRestore(clearDidChatChange: true)
                return false
            }
            applyLocalAttachment(for: target, tabID: currentTabID)
            guard isCurrentTranscriptPresentationHydrated else {
                debugLog("advanceRehydrateRestoreIfNeeded awaiting hydration")
                return true
            }
            let presentationRevision = currentTranscriptPresentationRevision
            debugLog("advanceRehydrateRestoreIfNeeded enter awaitingLayout", details: "presentationRevision=\(presentationRevision)")
            retainOnlyCurrentRehydrateLayoutSample(
                tabID: currentTabID,
                presentationRevision: presentationRevision
            )
            rehydrateRestorePhase = .awaitingLayout(
                tabID: currentTabID,
                presentationRevision: presentationRevision,
                target: target
            )
            scheduleAwaitingLayoutRestore(for: currentTabID, presentationRevision: presentationRevision, proxy: proxy)
            return true
        case let .awaitingLayout(tabID, presentationRevision, target):
            guard tabID == currentTabID else {
                endRehydrateRestore(clearDidChatChange: true)
                return false
            }
            guard !isUserInteractingWithScroll else {
                endRehydrateRestore(clearDidChatChange: true)
                return false
            }
            applyLocalAttachment(for: target, tabID: currentTabID)
            if !isCurrentTranscriptPresentationHydrated {
                rehydrateRestorePhase = .awaitingHydration(tabID: currentTabID, target: target)
                return true
            }
            let currentRevision = currentTranscriptPresentationRevision
            if currentRevision != presentationRevision {
                retainOnlyCurrentRehydrateLayoutSample(
                    tabID: currentTabID,
                    presentationRevision: currentRevision
                )
                rehydrateRestorePhase = .awaitingLayout(
                    tabID: currentTabID,
                    presentationRevision: currentRevision,
                    target: target
                )
                if !runInteractionSnapshot.runState.isActive {
                    scheduleAwaitingLayoutRestore(for: currentTabID, presentationRevision: currentRevision, proxy: proxy)
                }
            }
            return true
        case let .driving(tabID, presentationRevision, target):
            guard tabID == currentTabID else {
                debugLog("advanceRehydrateRestoreIfNeeded driving tab mismatch", details: "phaseTab=\(debugShortID(tabID)) currentTab=\(debugCurrentTabLabel)")
                endRehydrateRestore(clearDidChatChange: true)
                return false
            }
            guard !isUserInteractingWithScroll else {
                debugLog("advanceRehydrateRestoreIfNeeded canceled by user interaction")
                endRehydrateRestore(clearDidChatChange: true)
                return false
            }
            applyLocalAttachment(for: target, tabID: currentTabID)
            if !isCurrentTranscriptPresentationHydrated {
                debugLog("advanceRehydrateRestoreIfNeeded driving fell back to awaiting")
                rehydrateRestorePhase = .awaitingHydration(tabID: currentTabID, target: target)
                return true
            }
            let currentRevision = currentTranscriptPresentationRevision
            if case .liveBottom = target,
               runInteractionSnapshot.runState.isActive,
               !programmaticScrollGate.isInFlight,
               isNearBottom,
               AgentTranscriptRehydrateRestoreLayoutPolicy.hasValidLayoutSample(scrollMetrics)
            {
                // Once an actively streaming restore has landed near live bottom with a valid
                // layout sample, hand off to normal pinned-bottom maintenance instead of restarting
                // `.sessionSwitchRestore` on every streaming flush.
                markColdRestoreCompletion()
                endRehydrateRestore(clearDidChatChange: true)
                return false
            }
            if currentRevision != presentationRevision {
                debugLog("advanceRehydrateRestoreIfNeeded reassert restore", details: "oldRevision=\(presentationRevision) currentRevision=\(currentRevision)")
                retainOnlyCurrentRehydrateLayoutSample(
                    tabID: currentTabID,
                    presentationRevision: currentRevision
                )
                rehydrateRestorePhase = .driving(
                    tabID: currentTabID,
                    presentationRevision: currentRevision,
                    target: target
                )
                if runInteractionSnapshot.runState.isActive,
                   programmaticScrollGate.isInFlight || pendingBottomReveal?.restoreToken == rehydrateLayoutPassToken
                {
                    // Keep the reveal's deadline while its layout witness follows the new revision.
                    return true
                }
                if case .liveBottom = target {
                    markColdRestoreBottomRequest(corrective: false)
                }
                if let restoreIntent = rehydrateRestoreIntent(for: target, tabID: currentTabID) {
                    if pendingBottomReveal?.restoreToken != rehydrateLayoutPassToken {
                        requestScroll(proxy, intent: restoreIntent, immediate: true)
                    }
                } else {
                    finishRehydrateRestoreIfSettled()
                }
                return true
            }
            debugLog("advanceRehydrateRestoreIfNeeded driving waiting for settle")
            finishRehydrateRestoreIfSettled()
            return true
        }
    }

    enum RehydrateRestoreContinuationSource {
        case geometry
        case settled
    }

    func continueRehydrateRestoreIfNeeded(proxy: ScrollViewProxy, source: RehydrateRestoreContinuationSource) -> Bool {
        guard source == .settled else { return false }
        guard case let .driving(tabID, _, target) = rehydrateRestorePhase else { return false }
        guard case .liveBottom = target else { return false }
        guard tabID == currentTabID else { return false }
        guard !programmaticScrollGate.isInFlight else { return false }
        guard isCurrentTranscriptPresentationHydrated else { return false }
        guard !isUserInteractingWithScroll else { return false }
        guard !isNearBottom else { return false }
        let currentRevision = currentTranscriptPresentationRevision
        let retryKey = AgentTranscriptRehydrateRetryKey(
            tabID: tabID,
            presentationRevision: currentRevision,
            layoutPassToken: rehydrateLayoutPassToken
        )
        guard scrollEngine.rehydrate.claimSettledBottomRetry(
            for: retryKey, isStreaming: runInteractionSnapshot.runState.isActive
        ) else {
            debugLog("continueRehydrateRestoreIfNeeded reached retry limit", details: "presentationRevision=\(currentRevision)")
            cancelRehydrateRestore()
            return false
        }
        debugLog("continueRehydrateRestoreIfNeeded reassert bottom after settle", details: "presentationRevision=\(currentRevision)")
        rehydrateRestorePhase = .driving(tabID: tabID, presentationRevision: currentRevision, target: .liveBottom)
        markColdRestoreBottomRequest(corrective: true)
        requestScroll(proxy, intent: .bottom(animated: false, reason: .sessionSwitchRestore), immediate: true)
        publishStressTelemetrySnapshot()
        return true
    }

    func finishRehydrateRestoreIfSettled() {
        guard case let .driving(tabID, presentationRevision, target) = rehydrateRestorePhase else { return }
        debugLog("finishRehydrateRestoreIfSettled check", details: "phaseTab=\(debugShortID(tabID)) inFlight=\(programmaticScrollGate.isInFlight)")
        guard tabID == currentTabID else {
            endRehydrateRestore(clearDidChatChange: true)
            return
        }
        guard !programmaticScrollGate.isInFlight else { return }
        guard isCurrentTranscriptPresentationHydrated else { return }
        guard !isUserInteractingWithScroll else {
            endRehydrateRestore(clearDidChatChange: true)
            return
        }
        if case .liveBottom = target {
            guard canCompleteLiveBottomRehydrateRestore(
                tabID: tabID,
                presentationRevision: presentationRevision
            ) else {
                debugLog(
                    "finishRehydrateRestoreIfSettled awaiting valid layout",
                    details: "sample=\(String(describing: currentRehydrateLayoutSampleKey)) presentationRevision=\(presentationRevision) nearBottom=\(isNearBottom)"
                )
                return
            }
        }
        debugLog("finishRehydrateRestoreIfSettled completed")
        markColdRestoreCompletion()
        endRehydrateRestore(clearDidChatChange: true)
    }

    func clearPendingDetachedSettleCaptureState() {
        detachedRebase.clearSettleCapture()
    }

    enum AgentTranscriptAttachmentTarget {
        case liveBottom
        case detached(userInitiated: Bool)
    }

    func applyTranscriptAttachmentTarget(
        _ target: AgentTranscriptAttachmentTarget,
        syncToSession: Bool
    ) {
        switch target {
        case .liveBottom:
            clearPinnedTranscriptChangeSuppression()
            clearPinnedIdleTransitionManualDetach()
            clearManualDetachOverride()
            isPinnedToLiveBottom = true
            userDetachedAutoFollow = false
            userScroll.reset()
            bottomScrollOutcome.reset()
            resetPinnedBottomRequestState()
            resetDetachedRebaseTracking()
            clearPendingDetachedSettleCaptureState()
            detachedPresentationRevisionCheckToken &+= 1
            if syncToSession,
               let currentTabID
            {
                agentModeVM.setTranscriptDetachedFromLiveBottom(tabID: currentTabID, isDetached: false)
            }
        case let .detached(userInitiated):
            cancelBottomRevealIfNeeded()
            clearPinnedTranscriptChangeSuppression()
            clearPinnedIdleTransitionManualDetach()
            if userInitiated {
                cancelPendingScrollWork()
                armManualDetachOverride()
            }
            clearPinnedBottomProtection()
            isPinnedToLiveBottom = false
            resetPinnedBottomRequestState()
            repinGraceState = nil
            interruptSmoothPinnedSend(reason: userInitiated ? "detached" : "unpinned")
            userDetachedAutoFollow = true
            userScroll.reset()
            cancelPendingBottomScrollOutcome(reason: userInitiated ? "manualDetach" : "detachedStateChange")
            if syncToSession,
               let currentTabID
            {
                agentModeVM.setTranscriptDetachedFromLiveBottom(
                    tabID: currentTabID,
                    isDetached: true,
                    armingState: userInitiated ? .disarmedAfterManualDetach : nil
                )
            } else if userInitiated {
                setCurrentAutoFollowArmingState(.disarmedAfterManualDetach)
            }
        }
        #if DEBUG
            assertScrollStateInvariants()
        #endif
    }

    func applyStoredTranscriptViewportState(for tabID: UUID?) {
        agentModeVM.normalizeTranscriptFollowStateForViewActivation(tabID: tabID)
        clearManualDetachOverride()
        clearPinnedIdleTransitionManualDetach()
        clearPinnedTranscriptChangeSuppression()
        clearPinnedBottomProtection()
        userScroll.reset()
        bottomScrollOutcome.reset()
        // Always pin to the bottom when activating a session.
        applyTranscriptAttachmentTarget(.liveBottom, syncToSession: false)
        #if DEBUG
            assertScrollStateInvariants()
        #endif
    }

    func pinToLiveBottom() {
        let wasPinned = isPinnedToLiveBottom && !userDetachedAutoFollow
        if !wasPinned {
            invalidatePinnedMaintenance(.liveBottomReattached)
        }
        applyTranscriptAttachmentTarget(.liveBottom, syncToSession: true)
        #if DEBUG
            debugConsoleLog("pinToLiveBottom", details: "wasPinned=\(wasPinned)")
        #endif
        if !wasPinned {
            #if DEBUG
                if isStressHarnessEnabled {
                    stressTelemetryState.repinCount += 1
                }
            #endif
            publishStressTelemetrySnapshot()
        }
    }

    func handleStressForceDetach(proxy: ScrollViewProxy) {
        _ = proxy
        let wasAlreadyDetached = userDetachedAutoFollow && !isPinnedToLiveBottom
        detachFromLiveBottom(markUserDetached: true)
        #if DEBUG
            if isStressHarnessEnabled, wasAlreadyDetached {
                stressTelemetryState.detachCount += 1
                noteStressHarness("Force detach confirmed while already detached")
                publishStressTelemetrySnapshot()
            }
        #endif
    }

    #if DEBUG
    #endif

    func detachFromLiveBottom(markUserDetached: Bool, updateTranscriptWindowDetachment: Bool = true) {
        let wasPinned = isPinnedToLiveBottom && !userDetachedAutoFollow
        if wasPinned {
            invalidatePinnedMaintenance(.detached)
        }
        applyTranscriptAttachmentTarget(
            .detached(userInitiated: markUserDetached),
            syncToSession: updateTranscriptWindowDetachment
        )
        if wasPinned {
            #if DEBUG
                debugConsoleLog(
                    "detachFromLiveBottom",
                    details: "wasPinned=\(wasPinned) markUserDetached=\(markUserDetached) updateWindowDetachment=\(updateTranscriptWindowDetachment)"
                )
                if isStressHarnessEnabled {
                    stressTelemetryState.detachCount += 1
                }
            #endif
            publishStressTelemetrySnapshot()
        }
    }

    func handleInteractionBlockerPresented() {
        invalidatePinnedMaintenance(.blockerPresented)
        clearManualDetachOverride()
        shouldRestorePinnedBottomAfterBlocker = isPinnedToLiveBottom || (userDetachedAutoFollow && isDetachedAutoFollowRepinArmed && isNearBottom)
        cancelAllScheduledScrollWork()
        cancelScrollResponsivenessObservations()
        repinGraceState = nil
        interruptSmoothPinnedSend(reason: "blockerPresented")
        cancelRehydrateRestore()
        applyTranscriptAttachmentTarget(.detached(userInitiated: false), syncToSession: false)
        legacyIsNearBottom = false
        isUserInteractingWithScroll = false
        didChatChange = false
        #if DEBUG
            assertScrollStateInvariants()
        #endif
    }

    func restorePinnedBottomAfterBlockerIfNeeded(proxy: ScrollViewProxy) {
        guard shouldRestorePinnedBottomAfterBlocker else { return }
        shouldRestorePinnedBottomAfterBlocker = false
        pinToLiveBottom()
        beginRepinGrace(reason: .blockerDismissed)
        requestScroll(proxy, intent: .bottom(animated: false, reason: .blockerDismissed))
        #if DEBUG
            assertScrollStateInvariants()
        #endif
    }
}
