import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext
import SwiftUI

extension AgentModeChatDetailView {
    var chatTranscript: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                let viewport = transcriptViewport(proxy: proxy, geometry: geometry)
                let lifecycle = observeTranscriptLifecycle(viewport, proxy: proxy)
                let runState = observeTranscriptRunState(lifecycle, proxy: proxy)
                observeTranscriptRestoration(runState, proxy: proxy)
            }
        }
    }

    private func transcriptViewport(proxy: ScrollViewProxy, geometry: GeometryProxy) -> some View {
        ZStack(alignment: .bottomTrailing) {
            transcriptBottomRevealContent(proxy: proxy, geometry: geometry)

            #if DEBUG
                if let stressHarness {
                    AgentChatStressFrameProbeView(sampler: stressHarness.frameIntervalSampler)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            #endif

            AgentTranscriptScrollOverlayButtons(
                store: scrollEngine.scrollOverlayButtonStore,
                showsNavigationRail: transcriptSnapshot.showsNavigationRail,
                composerBottomInset: composerBottomInset,
                onForceDetach: {
                    #if DEBUG
                        handleStressForceDetach(proxy: proxy)
                    #endif
                },
                onScrollToTop: { handleTopButtonTap(proxy: proxy) },
                onPreviousResponse: { handleHopToPreviousResponseTap(proxy: proxy) },
                onNextResponse: { handleHopToNextResponseTap(proxy: proxy) },
                onToggleFoldAllTools: { handleToggleFoldAllToolsTap() },
                onScrollToBottom: { handleBottomButtonTap(proxy: proxy) }
            )
        }
    }

    private func transcriptBottomRevealContent(proxy: ScrollViewProxy, geometry: GeometryProxy) -> some View {
        versionedScrollableContent(proxy: proxy, viewport: geometry.size)
            .onReceive(NotificationCenter.default.publisher(for: NSScroller.preferredScrollerStyleDidChangeNotification)) { _ in
                transcriptScrollerStyle = NSScroller.preferredScrollerStyle
            }
            .onChange(of: geometry.size, initial: true) { _, size in
                scrollEngine.viewportSize = size
            }
            .onChange(of: bottomRevealScope) { _, scope in
                scrollEngine.historyPrepend.reset()
                if let pendingBottomReveal, pendingBottomReveal.request.scope != scope {
                    cancelBottomRevealIfNeeded()
                }
            }
            .onChange(of: transcriptSnapshot.renderEntries?.entries.last?.id) { _, _ in
                retargetBottomRevealIfNeeded()
            }
            .task(id: pendingBottomReveal?.request.witnessID) { [witnessID = pendingBottomReveal?.request.witnessID] in
                guard let witnessID else { return }
                // Give an already mounted row a layout pass without moving the viewport.
                do { try await Task.sleep(for: BottomReveal.revealDelay) } catch { return }
                applyBottomReveal(.reveal(witnessID))
            }
            .task(id: pendingBottomReveal?.request.id) { [id = pendingBottomReveal?.request.id] in
                guard let id else { return }
                do { try await Task.sleep(for: BottomReveal.deadline) } catch { return }
                applyBottomReveal(.deadline(id))
            }
    }

    private struct TranscriptPresentationChangeKey: Equatable {
        let tabID: UUID?
        let revision: Int
        let isCompressedHistoryRevealed: Bool
        let isTranscriptWindowExpanded: Bool
        let visibleBlockCount: Int
        let visibleRowCount: Int
        let lastRowID: UUID?
        let lastRowTextUTF8Count: Int
    }

    private var transcriptPresentationChangeKey: TranscriptPresentationChangeKey {
        let presentation = transcriptPresentation
        let lastRow = presentation.visibleRows.last
        return TranscriptPresentationChangeKey(
            tabID: presentation.tabID,
            revision: presentation.revision,
            isCompressedHistoryRevealed: presentation.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: presentation.isTranscriptWindowExpanded,
            visibleBlockCount: presentation.visibleBlocks.count,
            visibleRowCount: presentation.visibleRows.count,
            lastRowID: lastRow?.id,
            lastRowTextUTF8Count: lastRow?.text.utf8.count ?? 0
        )
    }

    private func observeTranscriptLifecycle(_ content: some View, proxy: ScrollViewProxy) -> some View {
        content
            .onAppear {
                if let currentTabID {
                    agentModeVM.setCompressedHistoryVisibility(tabID: currentTabID, isRevealed: showCompressedHistory)
                    agentModeVM.setTranscriptWindowExpanded(tabID: currentTabID, isExpanded: isTranscriptWindowExpanded)
                }
                debugLog("onAppear", details: "visibleBlocks=\(visibleTranscriptBlocks.count) rows=\(renderedTranscriptRows.count)")
                publishGroupingSnapshot()
                publishStressTelemetrySnapshot()
                lastSeenUserMessageID = latestTranscriptUserMessageID
                applyStoredTranscriptViewportState(for: currentTabID)
                let alreadyFreshScrollViewOnAppear = if #available(macOS 15.0, *) {
                    true
                } else {
                    false
                }
                armRehydrateRestore(for: currentTabID, alreadyResetScrollView: alreadyFreshScrollViewOnAppear)
                _ = advanceRehydrateRestoreIfNeeded(proxy: proxy)
                scrollEngine.lastHandledTranscriptPresentation = transcriptPresentation
                syncScrollOverlayButtons()
                #if DEBUG
                    assertScrollStateInvariants()
                #endif
            }
            .onDisappear {
                clearPinnedTranscriptChangeSuppression()
                clearPinnedIdleTransitionManualDetach()
                clearManualDetachOverride()
                cancelScrollResponsivenessObservations()
                cancelAllScheduledScrollWork()
                currentUserScrollPhase = .idle
                activeUserScrollSession = nil
                #if DEBUG
                    assertScrollStateInvariants()
                #endif
            }
            .onChange(of: transcriptPresentationChangeKey) { _, _ in
                let newSnapshot = transcriptPresentation
                let oldSnapshot = scrollEngine.lastHandledTranscriptPresentation ?? newSnapshot
                scrollEngine.lastHandledTranscriptPresentation = newSnapshot
                handleTranscriptPresentationChange(
                    from: oldSnapshot,
                    to: newSnapshot,
                    proxy: proxy
                )
            }
            .onChange(of: transcriptUI.disclosures.revision) { _, _ in
                syncScrollOverlayButtons()
            }
    }

    private func observeTranscriptRunState(_ content: some View, proxy: ScrollViewProxy) -> some View {
        content
            .onChange(of: runInteractionSnapshot.isWaitingForInstruction) { _, _ in
                guard isPinnedToLiveBottom, !isInteractionBlockerVisible, !isUserInteractingWithScroll else { return }
                requestPinnedLiveBottom(
                    proxy: proxy,
                    source: .waitingStateChange
                )
            }
            .onChange(of: runInteractionSnapshot.isAgentBusy) { _, busy in
                if busy {
                    guard isPinnedToLiveBottom,
                          !userDetachedAutoFollow,
                          !isInteractionBlockerVisible,
                          !isRehydrateRestoreActive,
                          !isUserInteractingWithScroll
                    else {
                        return
                    }
                    requestPinnedLiveBottom(
                        proxy: proxy,
                        source: .busyStateChange
                    )
                }
            }
            .onChange(of: runInteractionSnapshot.runState.isActive) { wasActive, isActive in
                if wasActive, !isActive {
                    clearPendingTranscriptChangePinnedMaintenance()
                    interruptSmoothPinnedSend(reason: "runStateBecameIdle")
                    let now = Date()
                    armPinnedIdleTransitionManualDetach(now: now)
                    if resolveIdleBoundaryDetachIfNeeded(currentMetrics: scrollMetrics, now: now) {
                        return
                    }
                    if activeUserScrollSession == nil {
                        clearPinnedIdleTransitionManualDetach()
                    }
                    if isPinnedToLiveBottom,
                       !userDetachedAutoFollow,
                       !isInteractionBlockerVisible,
                       !isUserInteractingWithScroll,
                       !isRehydrateRestoreActive,
                       scrollMetrics.distanceToBottom > Self.scrollToBottomSuccessDistanceThreshold
                    {
                        requestPinnedLiveBottom(
                            proxy: proxy,
                            source: .bottomClearanceChange
                        )
                    }
                    return
                }
                clearPinnedIdleTransitionManualDetach()
                guard !wasActive, isActive else { return }
                let expandedDynamicBlockCount = expandedDynamicToolSummaryBlockCount()
                guard expandedDynamicBlockCount > 0 else { return }
                #if DEBUG
                    if isStressHarnessEnabled {
                        noteStressHarness("Run-active summary collapse: expandedDynamicBlocks=\(expandedDynamicBlockCount) smoothPhase=\(String(describing: smoothPinnedSendState?.phase)) inFlight=\(programmaticScrollGate.isInFlight)")
                    }
                #endif
                if smoothPinnedSendState?.phase == .preservingBottomBeforeAnimation {
                    markSmoothPinnedSendLayoutMutation("runStateBecameActive")
                }
                guard isPinnedToLiveBottom,
                      !userDetachedAutoFollow,
                      !isInteractionBlockerVisible,
                      !isUserInteractingWithScroll,
                      !isRehydrateRestoreActive
                else {
                    return
                }
                if smoothPinnedSendState?.phase == .animatingToBottom {
                    interruptSmoothPinnedSend(reason: "runStateBecameActive")
                }
                requestPinnedLiveBottom(
                    proxy: proxy,
                    source: .transcriptChangeWhilePinned
                )
            }
            .onChange(of: transcriptBottomClearance) { _, _ in
                guard isPinnedToLiveBottom, !isInteractionBlockerVisible, !isUserInteractingWithScroll else { return }
                requestPinnedLiveBottom(
                    proxy: proxy,
                    source: .bottomClearanceChange
                )
            }
            .onChange(of: isInteractionBlockerVisible) { _, visible in
                if visible {
                    handleInteractionBlockerPresented()
                } else {
                    restorePinnedBottomAfterBlockerIfNeeded(proxy: proxy)
                }
            }
    }

    private func observeTranscriptRestoration(_ content: some View, proxy: ScrollViewProxy) -> some View {
        let attention = content
            .onReceive(agentModeVM.notificationAttention.revealRequests) { tabID in
                // A notification click routed here: pending cards render at the live bottom.
                guard tabID == currentTabID else { return }
                pinToLiveBottom()
            }
        #if DEBUG
            let observedContent = attention
                .onReceive(NotificationCenter.default.publisher(for: AgentChatStressHarness.forceDetachRequestedNotification)) { notification in
                    guard let stressHarness,
                          notification.object as AnyObject === stressHarness else { return }
                    handleStressForceDetach(proxy: proxy)
                }
        #else
            let observedContent = attention
        #endif
        return observedContent
            .onChange(of: currentTabID) { oldTabID, newTabID in
                debugLog("onChange currentTabID", details: "old=\(debugShortID(oldTabID)) new=\(debugShortID(newTabID))")
                invalidatePinnedMaintenance(.tabChanged)
                cancelAllScheduledScrollWork()
                cancelScrollResponsivenessObservations()
                clearPinnedTranscriptChangeSuppression()
                clearPinnedIdleTransitionManualDetach()
                clearManualDetachOverride()
                resetPinnedBottomRequestState()
                if showCompressedHistory {
                    showCompressedHistory = false
                }
                if isTranscriptWindowExpanded {
                    isTranscriptWindowExpanded = false
                }
                if let oldTabID {
                    agentModeVM.setCompressedHistoryVisibility(tabID: oldTabID, isRevealed: false)
                    agentModeVM.setTranscriptWindowExpanded(tabID: oldTabID, isExpanded: false)
                }
                if let newTabID {
                    agentModeVM.setCompressedHistoryVisibility(tabID: newTabID, isRevealed: false)
                    agentModeVM.setTranscriptWindowExpanded(tabID: newTabID, isExpanded: false)
                }
                pendingCompressionRestoreStrategy = nil
                scrollEngine.historyPrepend.reset()
                hasUserInteractedWithScroll = false
                isUserInteractingWithScroll = false
                repinGraceState = nil
                lastTranscriptChangePinnedMaintenanceRevision = nil
                _ = applyScrollMetrics(AgentTranscriptScrollMetrics())
                if legacyIsNearBottom {
                    legacyIsNearBottom = false
                }
                lastSeenUserMessageID = nil
                interruptSmoothPinnedSend(reason: "tabChange")
                if #unavailable(macOS 15.0) {
                    transcriptScrollResetRevision &+= 1
                }
                scrollEngine.rehydrate.coldRestoreStartedAt = nil
                clearLiveTranscriptViewportCaptureState(shouldResetDetachedRebaseTracking: true)
                applyStoredTranscriptViewportState(for: newTabID)
                armRehydrateRestore(for: newTabID, alreadyResetScrollView: true)
                _ = advanceRehydrateRestoreIfNeeded(proxy: proxy)
                scrollEngine.lastHandledTranscriptPresentation = transcriptPresentation
                syncScrollOverlayButtons()
                #if DEBUG
                    assertScrollStateInvariants()
                #endif
            }
            .onChange(of: restoreSignal) { oldSignal, newSignal in
                debugLog(
                    "onChange restoreSignal",
                    details: "oldTab=\(debugShortID(oldSignal.tabID)) newTab=\(debugShortID(newSignal.tabID)) oldHydrated=\(oldSignal.bindingsHydrated) newHydrated=\(newSignal.bindingsHydrated) oldRev=\(oldSignal.presentationRevision) newRev=\(newSignal.presentationRevision)"
                )
                if oldSignal.tabID == newSignal.tabID,
                   oldSignal.presentationRevision != newSignal.presentationRevision,
                   smoothPinnedSendState?.phase == .preservingBottomBeforeAnimation,
                   activeStressStreamingAssistantItem != nil
                {
                    markSmoothPinnedSendLayoutMutation("presentationRevisionChangedWhileStreaming")
                }
                let justMountedTranscriptScrollView = transcriptSnapshot.panePresentation == .transcript
                    && (oldSignal.tabID != newSignal.tabID || (!oldSignal.bindingsHydrated && newSignal.bindingsHydrated))
                if let remountKey = AgentTranscriptActivationRepaintRemountPolicy.remountKey(
                    oldSignal: oldSignal,
                    newSignal: newSignal,
                    currentTabID: currentTabID,
                    rehydratePhase: rehydrateRestorePhase,
                    lastRemountKey: activationRepaintRemountKey,
                    remountCount: activationRepaintRemountCount,
                    layoutPassToken: rehydrateLayoutPassToken,
                    isStreaming: runInteractionSnapshot.runState.isActive,
                    metrics: scrollMetrics
                ) {
                    if #available(macOS 15.0, *), justMountedTranscriptScrollView {
                        // `TranscriptScrollMountID` (`tabID` + `hasTranscript`) already mounted a
                        // fresh ScrollView for this tab/hydration transition; record the key
                        // without tearing it down a second time.
                        activationRepaintRemountKey = remountKey
                        activationRepaintRemountCount += 1
                    } else {
                        remountTranscriptForActivationRepaint(key: remountKey)
                    }
                }
                _ = advanceRehydrateRestoreIfNeeded(proxy: proxy)
            }
            .onChange(of: rehydrateRestorePhase) { oldPhase, newPhase in
                debugLog("onChange rehydrateRestorePhase", details: "old=\(debugDescription(for: oldPhase)) new=\(debugDescription(for: newPhase))")
                guard oldPhase.isActive, !newPhase.isActive else { return }
                applyPendingCompressionStrategy(proxy: proxy)
            }
            .onChange(of: showCompressedHistory) { _, isRevealed in
                if let currentTabID {
                    agentModeVM.setCompressedHistoryVisibility(tabID: currentTabID, isRevealed: isRevealed)
                }
                applyPendingCompressionStrategy(proxy: proxy)
            }
    }

    func handleTranscriptPresentationChange(
        from oldSnapshot: AgentTranscriptPresentationSnapshot,
        to newSnapshot: AgentTranscriptPresentationSnapshot,
        proxy: ScrollViewProxy
    ) {
        debugLog(
            "onChange transcriptPresentation",
            details: "oldRev=\(oldSnapshot.revision) newRev=\(newSnapshot.revision) oldBlocks=\(oldSnapshot.visibleBlocks.count) newBlocks=\(newSnapshot.visibleBlocks.count) oldRows=\(oldSnapshot.visibleRows.count) newRows=\(newSnapshot.visibleRows.count)"
        )

        let tailLengthChanged = oldSnapshot.visibleRows.last?.id == newSnapshot.visibleRows.last?.id
            && oldSnapshot.visibleRows.last?.text.utf8.count != newSnapshot.visibleRows.last?.text.utf8.count
        let visiblePresentationChanged = tailLengthChanged
            || newSnapshot.hasVisiblePresentationDelta(comparedTo: oldSnapshot)
        settlePendingHistoryPrependIfNeeded(metrics: scrollMetrics, proxy: proxy)
        guard visiblePresentationChanged else {
            return
        }
        let visibleBlocksChanged = tailLengthChanged || oldSnapshot.visibleBlocks != newSnapshot.visibleBlocks
        let visibleRowsChanged = tailLengthChanged || oldSnapshot.visibleRows != newSnapshot.visibleRows

        if showCompressedHistory != newSnapshot.isCompressedHistoryRevealed {
            showCompressedHistory = newSnapshot.isCompressedHistoryRevealed
        }
        if isTranscriptWindowExpanded != newSnapshot.isTranscriptWindowExpanded {
            isTranscriptWindowExpanded = newSnapshot.isTranscriptWindowExpanded
        }

        #if DEBUG
            if visibleBlocksChanged {
                stressHarness?.readingProbe?.retainFrames(for: Set(newSnapshot.visibleBlocks.map(\.id)))
            }
        #endif
        publishGroupingSnapshot()
        publishStressTelemetrySnapshot()

        let latestUserMessageID = newSnapshot.metadata.latestUserMessageID
        let didReceiveNewUserMessage = latestUserMessageID != nil
            && latestUserMessageID != oldSnapshot.metadata.latestUserMessageID
            && latestUserMessageID != lastSeenUserMessageID

        if smoothPinnedSendState?.phase == .preservingBottomBeforeAnimation {
            markSmoothPinnedSendLayoutMutation("presentationChanged")
        }

        if didReceiveNewUserMessage {
            lastSeenUserMessageID = latestUserMessageID
            if let latestUserMessageID,
               let userItem = newSnapshot.workingRows.last(where: { $0.id == latestUserMessageID })
               ?? newSnapshot.visibleRows.last(where: { $0.id == latestUserMessageID }),
               isPinnedToLiveBottom,
               !userDetachedAutoFollow,
               !isInteractionBlockerVisible,
               !isUserInteractingWithScroll,
               !isRehydrateRestoreActive
            {
                if beginSmoothPinnedSend(for: userItem) {
                    requestPinnedLiveBottom(proxy: proxy, source: .smoothSend)
                    scheduleStagedSmoothPinnedSendLaunchIfNeeded(proxy: proxy)
                } else {
                    requestPinnedLiveBottomForTranscriptChange(proxy: proxy)
                }
            } else if userDetachedAutoFollow,
                      !isPinnedToLiveBottom,
                      !isInteractionBlockerVisible,
                      !isRehydrateRestoreActive
            {
                pinToLiveBottom()
                requestScroll(
                    proxy,
                    intent: .bottom(animated: false, reason: .userSendWhileDetached),
                    immediate: true
                )
            }
        }

        if visibleBlocksChanged, shouldCoalesceVisibleBlockChurnDuringStagedSmoothSend() {
            markSmoothPinnedSendLayoutMutation("visibleBlockChurn")
        }

        if isPinnedToLiveBottom,
           !userDetachedAutoFollow,
           !isInteractionBlockerVisible,
           !isUserInteractingWithScroll,
           !isRehydrateRestoreActive,
           visibleBlocksChanged || visibleRowsChanged
        {
            requestPinnedLiveBottomForTranscriptChange(proxy: proxy)
        }

        _ = advanceRehydrateRestoreIfNeeded(proxy: proxy)
        syncScrollOverlayButtons()
    }

    @ViewBuilder
    func versionedScrollableContent(proxy: ScrollViewProxy, viewport: CGSize) -> some View {
        if #available(macOS 15.0, *) {
            modernScrollableContent(proxy: proxy, viewport: viewport)
        } else {
            scrollableContent(proxy: proxy, viewport: viewport)
        }
    }

    struct TranscriptScrollMountID: Hashable {
        let tabID: UUID?
        let revision: Int
        let hasTranscript: Bool
        var sessionIdentity: ObjectIdentifier?
        var bindingGeneration: UInt64?
    }

    struct BottomRevealScope: Equatable {
        let mount: TranscriptScrollMountID
        let target: AgentTranscriptPaneTarget
    }

    struct PendingSendReveal: Equatable {
        let scope: BottomRevealScope
        let submissionID: UUID

        /// A stale scroll request or a change in routing must not consume the send for a future mount.
        func claim(
            currentScope: BottomRevealScope,
            activeTabID: UUID?,
            destinationTabID: UUID?,
            lastPresented: inout [UUID: UUID]
        ) -> Bool {
            guard let tabID = scope.mount.tabID, tabID == activeTabID, tabID == destinationTabID,
                  scope == currentScope, scope.target.tabID == tabID,
                  lastPresented[tabID] != submissionID else { return false }
            lastPresented[tabID] = submissionID
            return true
        }
    }

    typealias BottomReveal = TranscriptBottomReveal<BottomRevealScope, AgentTranscriptRenderEntries.Entry.ID>

    struct PendingBottomReveal {
        var request: BottomReveal
        let restoreToken: UInt64?
        let outcomeGeneration: UInt64?
        let move: (AnyHashable) -> Void
        let place: () -> Void
        let correct: () -> Void
        let finish: () -> Void
    }

    var bottomRevealScope: BottomRevealScope {
        .init(
            mount: .init(
                tabID: currentTabID,
                revision: transcriptScrollResetRevision,
                hasTranscript: transcriptSnapshot.panePresentation == .transcript,
                sessionIdentity: transcriptUI.snapshot.paneTarget.scope?.sessionIdentity,
                bindingGeneration: transcriptUI.snapshot.paneTarget.scope?.bindingTransitionGeneration
            ),
            target: transcriptUI.snapshot.paneTarget
        )
    }

    static func bottomRevealScrollID(for entry: AgentTranscriptRenderEntries.Entry) -> AnyHashable {
        entry.isFirstInBlock ? AnyHashable(entry.block.id) : AnyHashable(entry.id)
    }

    func bottomRevealScrollID(for entry: AgentTranscriptRenderEntries.Entry) -> AnyHashable {
        Self.bottomRevealScrollID(for: entry)
    }

    func applyBottomReveal(_ event: BottomReveal.Event) {
        guard let reveal = pendingBottomReveal else { return }
        let entry = transcriptSnapshot.renderEntries?.entries.last
        var action = reveal.request.action(
            for: event, scope: bottomRevealScope, entryID: entry?.id, revision: currentTranscriptPresentationRevision,
            canScroll: currentTabID == agentModeVM.currentTabID && !isUserInteractingWithScroll && programmaticScrollGate.isInFlight
        )
        if let token = reveal.restoreToken {
            guard token == rehydrateLayoutPassToken else {
                cancelBottomRevealIfNeeded()
                return
            }
            action = scrollEngine.revealLayout.resolve(action, for: event, revision: currentTranscriptPresentationRevision)
        }
        switch action {
        case .ignore: break
        case .cancel: cancelBottomRevealIfNeeded()
        case .reveal:
            if let entry {
                scrollEngine.revealLayout.willMoveToRow(witnessID: reveal.request.witnessID)
                reveal.move(bottomRevealScrollID(for: entry))
            }
        case .finish:
            let restoring = reveal.restoreToken != nil
            let measuredAtBottom = if restoring {
                isNearBottom && currentRehydrateLayoutSampleKey != nil
                    && currentRehydrateLayoutSampleKey == currentRehydrateLayoutKey()
            } else {
                scrollMetrics.viewportHeight > 0 && scrollMetrics.distanceToBottom <= Self.scrollToBottomSuccessDistanceThreshold
            }
            let landing = scrollEngine.revealLayout.landing(
                for: event, witnessID: reveal.request.witnessID, measuredAtBottom: measuredAtBottom, restoring: restoring
            )
            switch landing {
            case .wait: break
            case .place:
                // Only a sample taken after this move can confirm it at the deadline.
                if restoring { currentRehydrateLayoutSampleKey = nil }
                reveal.place()
            case .finish, .finishInPlace, .correct:
                pendingBottomReveal = nil
                if landing == .finish { reveal.place() }
                if landing == .correct { reveal.correct() }
                reveal.finish()
            }
        }
    }

    func retargetBottomRevealIfNeeded() {
        guard var reveal = pendingBottomReveal else { return }
        let previousWitness = reveal.request.witnessID
        guard reveal.request.retarget(scope: bottomRevealScope, entryID: transcriptSnapshot.renderEntries?.entries.last?.id) else {
            cancelBottomRevealIfNeeded()
            return
        }
        if reveal.request.witnessID != previousWitness { pendingBottomReveal = reveal }
    }

    func cancelBottomRevealIfNeeded() {
        guard let reveal = pendingBottomReveal else { return }
        cancelPendingScrollWork(invalidatingReveal: true)
        cancelBottomRevealRestore(token: reveal.restoreToken, tabID: reveal.request.scope.target.tabID)
    }

    func cancelBottomRevealRestore(token: UInt64?, tabID: UUID?) {
        guard token == rehydrateLayoutPassToken, rehydrateRestorePhase.isActive,
              rehydrateRestorePhase.tabID == tabID else { return }
        cancelRehydrateRestore()
    }

    @available(macOS 15.0, *)
    func modernScrollableContent(proxy: ScrollViewProxy, viewport: CGSize) -> some View {
        let holdBottom = pendingBottomReveal?.request.scope == bottomRevealScope
            && AgentTranscriptRehydrateRestoreLayoutPolicy.holdsBottomDuringResize(
                phase: rehydrateRestorePhase, requestToken: pendingBottomReveal?.restoreToken,
                layoutPassToken: rehydrateLayoutPassToken, isUserScrolling: isUserInteractingWithScroll
            )
        // Keep the ScrollView identity stable across pinned/detached transitions.
        let mount = bottomRevealScope.mount
        return ModernTranscriptScrollContainer(
            holdBottom: holdBottom,
            didChatChange: didChatChange,
            offsetCommands: scrollEngine.contentOffsetCommandSubject,
            metricsFromGeometry: { geometry in
                scrollMetrics(from: geometry)
            },
            onMetricsChanged: { newMetrics in
                handleScrollDriverEvent(.metricsChanged(newMetrics), proxy: proxy)
            },
            onPhaseChanged: { oldPhase, newPhase, newMetrics in
                debugLog("scrollPhase", details: "old=\(oldPhase) new=\(newPhase)")
                handleScrollDriverEvent(
                    .phaseChanged(userScrollPhase(from: newPhase), metrics: newMetrics),
                    proxy: proxy
                )
            }
        ) {
            // SwiftUI can evaluate the outgoing container's content before replacing its
            // identity. Never build the new reader's rows inside the retiring loading view.
            if mount == bottomRevealScope.mount {
                messageListContent(viewport: viewport, proxy: proxy)
            }
        }
        .id(mount)
    }

    /// Single entry point for scroll reports coming back from the transcript scroll
    /// container (see `TranscriptScrollDriverEvent`).
    func handleScrollDriverEvent(_ event: TranscriptScrollDriverEvent, proxy: ScrollViewProxy) {
        switch event {
        case let .metricsChanged(newMetrics):
            handleScrollMetricsChanged(newMetrics, proxy: proxy)
        case let .phaseChanged(phase, metrics):
            handleScrollPhaseChanged(phase, metrics: metrics, proxy: proxy)
        }
    }

    func handleScrollMetricsChanged(_ newMetrics: AgentTranscriptScrollMetrics, proxy: ScrollViewProxy) {
        let oldMetrics = applyScrollMetrics(newMetrics)
        settlePendingHistoryPrependIfNeeded(metrics: newMetrics, proxy: proxy)
        syncScrollOverlayButtons()
        recordRehydrateLayoutSampleIfNeeded(metrics: newMetrics)
        recordPendingBottomScrollOutcomeLayoutMutationIfNeeded(oldMetrics: oldMetrics, newMetrics: newMetrics)
        recordUserScrollProgressIfNeeded(oldMetrics: oldMetrics, newMetrics: newMetrics)
        maybeAutoLoadOlderHistoryAtTop(metrics: newMetrics)
        recordScrollGeometryTransition(proxy: proxy, oldMetrics: oldMetrics, newMetrics: newMetrics)
        if isRehydrateRestoreActive {
            finishRehydrateRestoreIfSettled()
            return
        }
        if !runInteractionSnapshot.runState.isActive,
           resolveIdleBoundaryDetachIfNeeded(currentMetrics: newMetrics)
        {
            return
        }
        guard let session = activeUserScrollSession else { return }
        guard !programmaticScrollGate.isInFlight else { return }
        guard !isInteractionBlockerVisible else { return }
        if AgentTranscriptAutoFollowRearmPolicy.shouldDetachFromLiveBottom(
            runtime: makeScrollRuntimeState(distanceToBottom: newMetrics.distanceToBottom),
            latestManualIntent: session.latestIntent,
            progress: makeViewportProgress(
                baselineDistanceToBottom: session.baselineMetrics.distanceToBottom,
                baselineVisibleMinY: session.baselineMetrics.visibleMinY,
                currentDistanceToBottom: newMetrics.distanceToBottom,
                currentVisibleMinY: newMetrics.visibleMinY
            ),
            minimumViewportEscapeDistance: Self.detachDistanceThreshold,
            suppressGeometryDetach: shouldSuppressGeometryDrivenPinnedDetach(),
            suppressRepinGraceDetach: shouldSuppressRepinGraceDetach(newMetrics: newMetrics)
        ) {
            detachFromLiveBottom(markUserDetached: true)
        }
    }

    func handleScrollPhaseChanged(
        _ phase: AgentTranscriptUserScrollPhase,
        metrics: AgentTranscriptScrollMetrics,
        proxy: ScrollViewProxy
    ) {
        currentUserScrollPhase = phase
        switch phase {
        case .tracking, .interacting, .decelerating:
            cancelBottomRevealIfNeeded()
            _ = applyScrollMetrics(metrics)
            beginUserScrollInteractionIfNeeded(
                proxy: proxy,
                phase: phase,
                metrics: metrics
            )
        case .idle:
            _ = applyScrollMetrics(metrics)
            finalizeUserScrollInteraction(proxy: proxy, finalMetrics: metrics)
        case .animating:
            if !programmaticScrollGate.isInFlight {
                cancelInvalidPendingBottomScrollOutcome(reason: "manualAnimation")
            }
        }
    }

    func scrollableContent(proxy: ScrollViewProxy, viewport: CGSize) -> some View {
        ScrollView {
            messageListContent(viewport: viewport, proxy: proxy)
                .background {
                    LegacyTranscriptScrollObserver {
                        scrollEngine.historyPrepend.userMoved()
                        syncScrollOverlayButtons()
                    }
                    .allowsHitTesting(false)
                }
        }
        .id(bottomRevealScope.mount)
        .coordinateSpace(name: TranscriptBottomRevealFrameKey.coordinateSpace)
        .accessibilityIdentifier("agentTranscript.scrollView")
        .transaction { txn in
            if didChatChange { txn.disablesAnimations = true }
        }
    }

    /// AppKit can offer the entire frame before it knows the document height.
    /// Account for the legacy scroller up front so a long reply wraps at its final width.
    static func transcriptWidthLimit(for viewport: CGSize, style: NSScroller.Style) -> CGFloat {
        guard style == .legacy, viewport.width > 0, viewport.width.isFinite else { return .infinity }
        let width = NSScrollView.contentSize(
            forFrameSize: viewport, horizontalScrollerClass: nil, verticalScrollerClass: NSScroller.self,
            borderType: .noBorder, controlSize: .regular, scrollerStyle: style
        ).width
        return width > 0 ? width : .infinity
    }

    @ViewBuilder
    func messageListContent(
        viewport: CGSize,
        proxy: ScrollViewProxy
    ) -> some View {
        let snapshot = transcriptSnapshot
        let hasRows = snapshot.panePresentation == .transcript
        // Keep the native proposal for ordinary history so LazyVStack can estimate
        // the visible range. Only a large unsplit reply needs a stable wrapping width.
        let width: CGFloat = if hasRows, snapshot.renderEntries?.largeUnsplitReplyID != nil {
            Self.transcriptWidthLimit(for: viewport, style: transcriptScrollerStyle)
        } else {
            .infinity
        }
        let content = messagesStack()
            .background {
                AgentTranscriptPendingSubmissionObserver(
                    composerUI: agentModeVM.ui.composer,
                    scope: bottomRevealScope
                ) { reveal in
                    guard reveal.claim(
                        currentScope: bottomRevealScope,
                        activeTabID: agentModeVM.currentTabID,
                        destinationTabID: agentModeVM.ui.composer.pendingSubmissions[reveal.submissionID]?.destinationTabID,
                        lastPresented: &lastPresentedPendingSendByTab
                    ) else { return }
                    pinToLiveBottom()
                    requestScroll(proxy, intent: .bottom(animated: false, reason: .userSendWhileDetached), immediate: true)
                }
            }
            .padding()
            .frame(
                maxWidth: width,
                minHeight: viewport.height,
                alignment: hasRows ? .topLeading : .center
            )
        #if DEBUG
            if stressHarness != nil {
                content
                    .environment(\.collectsAgentToolCardRenderStates, true)
                    .onPreferenceChange(AgentToolCardRenderStatePreferenceKey.self) { states in
                        visibleToolCardRenderStatesByID = states
                        publishStressTelemetrySnapshot()
                    }
            } else {
                content
            }
        #else
            content
        #endif
    }

    func messagesStack() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            messageRowsContent
            liveTranscriptTail
        }
    }

    @ViewBuilder
    var messageRowsContent: some View {
        topSentinel
        if shouldShowStreamingHistoryIndicator {
            streamingHistoryIndicator
        } else if shouldShowBeginningOfRetainedHistoryIndicator {
            beginningOfRetainedHistoryIndicator
        }
        switch transcriptSnapshot.panePresentation {
        case .transcript:
            transcriptBlockRows(blocks: visibleTranscriptBlocks)
        case .welcome:
            emptyStateView
        case .restoring:
            restoringPaneView
        case .resolving, .sendingFirstMessage:
            EmptyView()
        case let .unavailable(reason, retry):
            unavailablePaneView(reason: reason, retry: retry)
        case let .workspaceActivationFailed(owner):
            workspaceActivationFailureView(owner: owner)
        case .runningOrWaiting:
            // The existing run indicator and interaction cards below present current run facts; show
            // fallback copy only when neither is visible.
            if let fallback = AgentTranscriptPanePresentation.runningOrWaitingFallback(
                isWaitingForInput: isRunWaitingForInput,
                isRunIndicatorVisible: shouldShowRunningIndicator,
                isInteractionCardVisible: hasVisibleRunInteractionCard
            ) {
                Text(fallback)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 14, weight: .medium))
                    .foregroundColor(.secondary)
            }
        }
    }

    /// Keep the active interaction state and the live-bottom scroll target mounted while history is lazy.
    @ViewBuilder
    var liveTranscriptTail: some View {
        runningIndicatorSlot.background {
            if let witnessID = pendingBottomReveal?.request.witnessID {
                GeometryReader { geometry in
                    let witness = TranscriptBottomRevealFrame(
                        requestID: witnessID,
                        presentationRevision: currentTranscriptPresentationRevision,
                        frame: geometry.frame(in: .named(TranscriptBottomRevealFrameKey.coordinateSpace))
                    )
                    Color.clear
                        .onAppear { applyBottomReveal(.tail(witness)) }
                        .onChange(of: witness) { _, updated in applyBottomReveal(.tail(updated)) }
                }
            }
        }
        DelegationApprovalSlot(
            windowID: windowID,
            tabID: currentTabID,
            sessionID: currentTabID.flatMap { agentModeVM.sessions[$0]?.activeAgentSessionID },
            runtime: AgentSessionLinkRuntimeBridge.shared.delegationScopes
        )
        if let request = runInteractionSnapshot.pendingCodexHookReview {
            let command = agentModeVM.activeSession?.activeAgentSessionID.flatMap { try? agentModeVM.runtimeCommand(sessionID: $0) }
            let runtime = agentModeVM.interactionRuntime
            CodexHookReviewCard(
                request: request,
                isStrictModeEnabled: {
                    command.map { runtime.isCodexHookApprovalStrictModeEnabled(for: $0.writer.session) } ?? true
                },
                onDecision: { decision in
                    guard let command else { throw AgentCodexHookReviewResolutionError.staleWriter }
                    try await runtime.submitCodexHookReviewDecision(
                        command: command,
                        requestID: request.id,
                        decision: decision
                    )
                }
            )
            .id("pendingCodexHookReview")
            .transition(.opacity)
        } else if let review = runInteractionSnapshot.pendingApplyEditsReview {
            let command = agentModeVM.activeSession?.activeAgentSessionID.flatMap { try? agentModeVM.runtimeCommand(sessionID: $0) }
            let runtime = agentModeVM.interactionRuntime
            AgentApplyEditsReviewCard(
                review: review,
                onAccept: {
                    guard let command else { return }
                    Task { await runtime.submitApplyEditsReviewDecision(command: command, reviewID: review.id, decision: .accept) }
                },
                onReject: { reason in
                    guard let command else { return }
                    Task { await runtime.submitApplyEditsReviewDecision(command: command, reviewID: review.id, decision: .reject(reason: reason)) }
                }
            )
            .id("pendingApplyEditsReview")
            .transition(.opacity)
        } else if let mergeReview = runInteractionSnapshot.pendingWorktreeMergeReview {
            let command = agentModeVM.activeSession?.activeAgentSessionID.flatMap { try? agentModeVM.runtimeCommand(sessionID: $0) }
            let runtime = agentModeVM.interactionRuntime
            AgentWorktreeMergeReviewCard(
                review: mergeReview,
                onAccept: {
                    guard let command else { return }
                    runtime.submitWorktreeMergeReviewDecision(
                        command: command,
                        reviewID: mergeReview.id,
                        decision: .accept
                    )
                },
                onCancel: { reason in
                    guard let command else { return }
                    runtime.submitWorktreeMergeReviewDecision(
                        command: command,
                        reviewID: mergeReview.id,
                        decision: .reject(reason: reason)
                    )
                }
            )
            .id("pendingWorktreeMergeReview")
            .transition(.opacity)
        } else if let approval = runInteractionSnapshot.pendingApproval {
            let session = agentModeVM.activeSession
            let command = session?.activeAgentSessionID.flatMap { try? agentModeVM.runtimeCommand(sessionID: $0) }
            let runtime = agentModeVM.interactionRuntime
            let allowsRememberedDecision: Bool = if let session, session.permissionProfile != .mcpSafeDefaults,
                                                    let decision = approval.rememberedDecision
            {
                AgentSessionInteractionRuntime.allowsApprovalDecision(decision, request: approval, session: session, rememberExplicitSessionApproval: true)
            } else {
                false
            }
            AgentApprovalCard(
                request: approval,
                allowsRememberedDecision: allowsRememberedDecision,
                onDecision: { decision in
                    guard let command else { return }
                    runtime.submitApprovalDecision(
                        command: command, requestID: approval.id, decision: decision, rememberExplicitSessionApproval: true
                    )
                }
            )
            .id("pendingApproval")
            .transition(.opacity)
        } else if let request = runInteractionSnapshot.pendingPermissionsRequest {
            let command = agentModeVM.activeSession?.activeAgentSessionID.flatMap { try? agentModeVM.runtimeCommand(sessionID: $0) }
            let runtime = agentModeVM.interactionRuntime
            AgentPermissionsApprovalCard(request: request, onDecision: { decision in
                guard let command else { return }
                runtime.submitPermissionsDecision(command: command, requestID: request.id, decision: decision)
            })
            .id("pendingPermissions")
            .transition(.opacity)
        } else if let request = runInteractionSnapshot.pendingMCPElicitationRequest {
            let command = agentModeVM.activeSession?.activeAgentSessionID.flatMap { try? agentModeVM.runtimeCommand(sessionID: $0) }
            let runtime = agentModeVM.interactionRuntime
            AgentMCPElicitationCard(
                request: request,
                onResponse: { response in
                    guard let command else { return }
                    runtime.submitMCPElicitationResponse(command: command, requestID: request.id, response: response)
                }
            )
            .id("pendingMCPElicitation")
            .transition(.opacity)
        } else if let request = runInteractionSnapshot.pendingUserInputRequest {
            let command = agentModeVM.activeSession?.activeAgentSessionID.flatMap { try? agentModeVM.runtimeCommand(sessionID: $0) }
            let runtime = agentModeVM.interactionRuntime
            let cancelTarget = runInteractionSnapshot.pendingUserInputCancelTarget
            AgentRequestUserInputCard(
                request: request,
                allowsRememberedDecision: agentModeVM.codexRememberedApprovalAllowed(for: currentTabID),
                pendingFocusStore: runInteractionUI,
                pendingFocusTabID: currentTabID,
                onSubmit: { response in
                    guard let command else { return }
                    runtime.submitUserInputResponse(command: command, requestID: request.id, response: response)
                },
                onStop: {
                    guard let cancelTarget else { return }
                    Task {
                        _ = await agentModeVM.cancelAgentRun(target: cancelTarget, completion: .terminalPublished)
                    }
                }
            )
            .id("pendingUserInputRequest")
            .transition(.opacity)
        } else if let pendingAskUser = runInteractionSnapshot.pendingAskUser {
            let command = agentModeVM.activeSession?.activeAgentSessionID.flatMap { try? agentModeVM.runtimeCommand(sessionID: $0) }
            let runtime = agentModeVM.interactionRuntime
            AgentAskUserWizardCard(
                pending: pendingAskUser,
                onDraftChange: { questionID, draft in
                    guard let command else { return }
                    runtime.updateAskUserDraft(
                        command: command,
                        interactionID: pendingAskUser.interaction.id,
                        questionID: questionID,
                        draft: draft
                    )
                },
                onQuestionIndexChange: { index in
                    guard let command else { return }
                    runtime.updateAskUserQuestionIndex(
                        command: command,
                        interactionID: pendingAskUser.interaction.id,
                        index: index
                    )
                },
                onSubmit: {
                    guard let command else { return }
                    _ = try? runtime.resolveAskUserResponse(command: command, interactionID: pendingAskUser.interaction.id, skipAll: false)
                },
                onSkipAll: {
                    guard let command else { return }
                    runtime.skipAskUser(command: command, interactionID: pendingAskUser.interaction.id)
                },
                onUserActivity: {
                    guard let command else { return }
                    runtime.noteAskUserCardActivity(command: command, interactionID: pendingAskUser.interaction.id)
                },
                pendingFocusStore: runInteractionUI,
                pendingFocusTabID: currentTabID
            )
            .id("pendingAskUser")
            .transition(.opacity)
        } else if let conflict = runInteractionSnapshot.activeWorktreeMergeConflict {
            AgentWorktreeMergeConflictCard(
                operation: conflict,
                onContinue: {
                    guard let agentSessionID = runInteractionSnapshot.activeAgentSessionID else { return }
                    Task { @MainActor in
                        _ = try? await agentModeVM.continueWorktreeMerge(
                            sessionID: agentSessionID,
                            operationID: conflict.id,
                            confirmed: true
                        )
                    }
                },
                onAbort: {
                    guard let agentSessionID = runInteractionSnapshot.activeAgentSessionID else { return }
                    Task { @MainActor in
                        _ = try? await agentModeVM.abortWorktreeMerge(
                            sessionID: agentSessionID,
                            operationID: conflict.id,
                            confirmed: true
                        )
                    }
                }
            )
            .id("activeWorktreeMergeConflict")
            .transition(.opacity)
        }
        AgentPendingComposerSubmissionView(composerUI: agentModeVM.ui.composer, tabID: currentTabID) { id in
            Task { await agentModeVM.cancelPresentedComposerSubmission(id: id) }
        }
        bottomTarget
        versionedBottomSentinel
    }

    // MARK: - Structured Transcript Rows

    struct TranscriptRenderContext {
        let isContextBuilderQuestionActive: Bool
        let activeContextBuilderCallID: UUID?
        let activeContextBuilderResultID: UUID?
        let mostRecentEditID: UUID?

        let interactionBlockerVisible: Bool
    }

    @ViewBuilder
    func transcriptBlockRows(blocks: [AgentTranscriptRenderBlock]) -> some View {
        let isContextBuilderQuestionActive = isContextBuilderQuestionPresented
        let renderMetadata = transcriptRenderMetadata(for: blocks)
        let renderContext = TranscriptRenderContext(
            isContextBuilderQuestionActive: isContextBuilderQuestionActive,
            activeContextBuilderCallID: renderMetadata.activeContextBuilderCallItemID,
            activeContextBuilderResultID: renderMetadata.activeContextBuilderResultItemID,
            mostRecentEditID: renderMetadata.mostRecentEditItemID,

            interactionBlockerVisible: isInteractionBlockerVisible
        )
        let transcript = transcriptSnapshot
        let runInteraction = runInteractionSnapshot
        let renderEntries = transcript.renderEntries
        let ownerTabID = transcript.presentation.tabID ?? transcript.currentTabID ?? currentTabID
        let ownerWorkspaceID = transcript.paneTarget.scope?.owner.workspaceID ?? oracleViewModel.workspaceManager.activeWorkspaceID
        let ephemeralToolResultPayloads = ownerTabID.flatMap { agentModeVM.sessions[$0]?.ephemeralToolResultPayloadByItemID } ?? [:]
        let rowListContext = AgentTranscriptRowListContext(
            windowID: windowID,
            ownerTabID: ownerTabID,
            ownerWorkspaceID: ownerWorkspaceID,
            lockTargetID: transcript.presentation.metadata.dynamicSummaryLockTargetTurnID,
            renderContext: renderContext,
            runContext: .init(from: runInteraction),
            ephemeralToolResultPayloads: ephemeralToolResultPayloads,
            rawToolResultPayloadRevisionByItemID: transcript.presentation.rawToolResultPayloadRenderRevisionByItemID,
            runtimeFooterByItemID: transcript.runtimeFooterByItemID,
            activeBashLiveExecutionByItemID: transcript.activeBashLiveExecutionByItemID,
            codexManagedLoginAction: codexManagedLoginAction,
            agentModeVM: agentModeVM,
            promptManager: promptManager,
            contextBuilderAgentVM: contextBuilderAgentVM,
            revealEntryID: pendingBottomReveal?.request.entryID,
            revealWitnessID: pendingBottomReveal?.request.witnessID,
            revealRevision: currentTranscriptPresentationRevision,
            onWitness: { witness in
                applyBottomReveal(.row(witness, viewport: scrollEngine.viewportSize))
            },
            renderBlock: { entry in
                AnyView(transcriptBlockView(entry: entry, renderContext: renderContext))
            },
            hasStressReadingProbe: {
                #if DEBUG
                    return stressHarness?.readingProbe != nil
                #else
                    return false
                #endif
            }(),
            onStressReadingFrame: { blockID, frame in
                #if DEBUG
                    recordStressReadingFrame(blockID: blockID, frame: frame)
                #endif
            }
        )
        AgentTranscriptRowList(
            entries: renderEntries?.entries ?? [],
            measureTail: renderEntries?.largeUnsplitReplyID != nil,
            context: rowListContext
        )
        .id(currentTabID)
        .environment(\.agentTranscriptBulkToolDisclosureRevision, transcriptUI.disclosures.revision)
        .messageTimestampEnvironment()
    }

    @ViewBuilder
    func transcriptBlockView(entry: AgentTranscriptRenderEntries.Entry, renderContext: TranscriptRenderContext) -> some View {
        let block = entry.block
        switch block.kind {
        case .activityCluster:
            expandableTranscriptBlock(block) { isExpanded in
                clusterSummaryLabel(for: block, isExpanded: isExpanded)
            } expandedContent: {
                expandedTranscriptSurface {
                    transcriptBlockContent(block: block, renderContext: renderContext)
                }
            }
            .accessibilityIdentifier("agentTranscript.activityCluster")
        case .collapsedHistoryRange:
            transcriptBlockRow {
                collapsedHistoryRangeRow(for: block)
            }
            .accessibilityIdentifier("agentTranscript.collapsedHistoryRange")
        case .groupedHistory:
            let showInline = showsInlineAssistantRows(for: block)
            expandableTranscriptBlock(block) { isExpanded in
                groupedHistorySummaryLabel(for: block, showingMessages: showInline || isExpanded)
            } expandedContent: {
                if block.groupedHistory != nil {
                    expandedTranscriptSurface {
                        expandedGroupedContent(entries: entry.groupedChildren, renderContext: renderContext)
                    }
                }
            }
            .accessibilityIdentifier("agentTranscript.groupedHistory")
            if showInline {
                transcriptBlockContent(block: block, renderContext: renderContext)
            }
        default:
            VStack(alignment: .leading, spacing: 8) {
                let transcript = transcriptSnapshot
                let runInteraction = runInteractionSnapshot
                let lockTargetID = transcript.presentation.metadata.dynamicSummaryLockTargetTurnID
                ForEach(block.rows) { item in
                    transcriptRowView(
                        item: item,
                        block: block,
                        renderContext: renderContext,
                        autoExpandEnabled: toolCardAutoExpandEnabled(for: block, lockTargetID: lockTargetID),
                        transcript: transcript,
                        runInteraction: runInteraction
                    )
                }
            }
        }
    }

    // MARK: - Run-Scoped Tool Cancel Context

    /// Whether a tool-call item in the given block is eligible for a header cancel button.
    /// Only shows for current-turn items in non-archived, full-retention blocks during an active run.
    func showRunScopedToolCancel(
        for item: AgentChatItem,
        in block: AgentTranscriptRenderBlock,
        runInteraction: AgentRunInteractionUISnapshot
    ) -> Bool {
        guard runInteraction.runState == .running,
              runInteraction.activeRunID != nil,
              !block.isArchived,
              block.retentionTier == .full,
              item.kind == .toolCall
        else { return false }
        // Only show cancel for items after the latest user message in this turn
        if let latestUserSeqIndex = runInteraction.latestUserSequenceIndex,
           item.sequenceIndex > latestUserSeqIndex
        {
            return true
        }
        return false
    }

    func transcriptRowView(
        item: AgentChatItem,
        block: AgentTranscriptRenderBlock,
        renderContext: TranscriptRenderContext,
        autoExpandEnabled: Bool,
        transcript: AgentTranscriptUISnapshot,
        runInteraction: AgentRunInteractionUISnapshot
    ) -> some View {
        let showCancel = showRunScopedToolCancel(for: item, in: block, runInteraction: runInteraction)
        let ownerTabID = transcript.presentation.tabID ?? transcript.currentTabID ?? currentTabID
        let ownerWorkspaceID = transcript.paneTarget.scope?.owner.workspaceID ?? oracleViewModel.workspaceManager.activeWorkspaceID
        let isToolRow = item.kind == .toolCall || item.kind == .toolResult
        let handoffDefaults = isToolRow ? nil : AgentRowHandoffDefaults(from: runInteraction)
        let rawToolResultPayload: String? = item.kind == .toolResult
            ? agentModeVM.rawToolResultPayloadForRendering(tabID: ownerTabID, itemID: item.id)
            : nil
        return AgentTranscriptRow(
            inputs: .init(
                item: item,
                isMostRecentEditBubble: item.id == renderContext.mostRecentEditID,
                windowID: windowID, workspaceID: ownerWorkspaceID, tabID: ownerTabID,
                suppressAskUserTranscriptUI: renderContext.isContextBuilderQuestionActive,
                activeContextBuilderCallID: renderContext.activeContextBuilderCallID,
                activeContextBuilderResultID: renderContext.activeContextBuilderResultID,
                rawToolResultPayload: rawToolResultPayload,
                rawToolResultPayloadRenderRevision: transcript.presentation.rawToolResultPayloadRenderRevisionByItemID[item.id] ?? 0,
                cancelRunID: showCancel ? runInteraction.activeRunID : nil,
                handoffDefaults: handoffDefaults,
                runtimeFooter: transcript.runtimeFooterByItemID[item.id],
                autoExpandEnabled: autoExpandEnabled,
                liveBashExecution: transcript.activeBashLiveExecutionByItemID[item.id],
                approvalVisible: renderContext.interactionBlockerVisible
            ),
            agentModeVM: agentModeVM,
            promptManager: promptManager,
            contextBuilderAgentVM: contextBuilderAgentVM,
            codexManagedLoginAction: item.kind == .error && CodexManagedAuthRecoveryClassifier.preservesAsUserFacingGuidance(item.text) ? codexManagedLoginAction : nil
        )
        .equatable()
        .id(item.id)
    }

    static func toolCardAutoExpandEnabled(for block: AgentTranscriptRenderBlock, lockTargetID: UUID?) -> Bool {
        block.turnID != lockTargetID
            && !block.isArchived
            && block.retentionTier == .full
            && block.kind != .activityCluster
            && block.kind != .groupedHistory
    }

    func toolCardAutoExpandEnabled(for block: AgentTranscriptRenderBlock, lockTargetID: UUID?) -> Bool {
        Self.toolCardAutoExpandEnabled(for: block, lockTargetID: lockTargetID)
    }

    /// Per-item auto-expand policy that allows bash to auto-expand inside grouped/cluster blocks
    /// while keeping other tools collapsed in those contexts.
    func toolCardAutoExpandEnabled(for item: AgentChatItem, in block: AgentTranscriptRenderBlock, lockTargetID: UUID?) -> Bool {
        guard block.turnID != lockTargetID, !block.isArchived, block.retentionTier == .full else {
            return false
        }
        if block.kind == .activityCluster || block.kind == .groupedHistory {
            // Only bash cards are allowed to auto-expand inside grouped/cluster blocks.
            return normalizedToolCardName(item.toolName) == "bash"
        }
        return true
    }

    func expandableTranscriptBlock(
        _ block: AgentTranscriptRenderBlock,
        @ViewBuilder summary: (Bool) -> some View,
        @ViewBuilder expandedContent: () -> some View
    ) -> some View {
        let supportsExpansion = block.supportsActivityExpansion
        let persistedExpansion = persistedTranscriptBlockExpansion(for: block)
        let isExpanded = supportsExpansion && persistedExpansion
        return transcriptBlockRow {
            VStack(alignment: .leading, spacing: 8) {
                if !supportsExpansion {
                    summary(isExpanded)
                } else {
                    Button {
                        let nextExpanded = !persistedExpansion
                        transcriptUI.disclosures.setBlockDisclosureChoice(
                            nextExpanded,
                            workspaceID: transcriptDisclosureWorkspaceID,
                            tabID: transcriptDisclosureTabID,
                            blockID: block.id
                        )
                        syncScrollOverlayButtons()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            summary(isExpanded)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if isExpanded {
                    expandedContent()
                }
            }
        }
    }

    func expandedTranscriptSurface(@ViewBuilder content: () -> some View) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.08), lineWidth: 0.5)
            )
    }

    func transcriptBlockRow(@ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 0) {
            content()
                .frame(maxWidth: 760, alignment: .leading)
            Spacer(minLength: 40)
        }
    }

    func clusterSummaryLabel(for block: AgentTranscriptRenderBlock, isExpanded: Bool) -> some View {
        collapsedSummaryLabelContent(
            display: collapsedSummaryDisplay(
                for: block.clusterSummary,
                fallbackCount: block.clusterSummary?.toolCount ?? block.rows.count,
                fallbackText: nil
            )
        )
    }

    func groupedHistorySummaryLabel(for block: AgentTranscriptRenderBlock, showingMessages: Bool) -> some View {
        let summary = block.groupedHistory?.summary
        var display = collapsedSummaryDisplay(for: summary)
        if showingMessages, !block.rows.isEmpty {
            // detailText can also contain the narration. Keep only tool metadata.
            display = .init(
                title: display.title, count: display.count,
                detailText: display.toolGroupText ?? collapsedSummaryToolGroupText(toolSummary: summary?.toolSummary),
                status: display.status
            )
        }
        return collapsedSummaryLabelContent(display: display)
    }

    func collapsedSummaryDisplay(
        for summary: AgentTranscriptClusterSummary?,
        fallbackCount: Int,
        fallbackText: String?
    ) -> AgentTranscriptCollapsedSummaryDisplay {
        if let display = summary?.collapsedDisplay {
            return display
        }
        return AgentTranscriptCollapsedSummaryDisplay(
            title: summaryTitle(for: summary, fallbackCount: fallbackCount),
            count: fallbackCount > 0 ? fallbackCount : nil,
            detailText: collapsedSummaryInlineDetailText(
                narration: collapsedInlineNarrationText(summary?.shortNarration),
                toolSummary: summary,
                fallbackText: fallbackText
            ),
            status: collapsedSummaryStatus(for: summary)
        )
    }

    func collapsedSummaryDisplay(
        for summary: AgentTranscriptGroupedHistorySummary?
    ) -> AgentTranscriptCollapsedSummaryDisplay {
        if let display = summary?.collapsedDisplay {
            return display
        }
        let toolSummary = summary?.toolSummary
        let hiddenToolCardCount = summary?.hiddenToolCardCount ?? 0
        return AgentTranscriptCollapsedSummaryDisplay(
            title: groupedSummaryTitle(summary: summary),
            count: hiddenToolCardCount > 0 ? hiddenToolCardCount : nil,
            detailText: collapsedSummaryInlineDetailText(
                narration: collapsedInlineNarrationText(toolSummary?.shortNarration),
                toolSummary: toolSummary,
                fallbackText: groupedSummaryFallbackText(summary: summary)
            ),
            status: collapsedSummaryStatus(for: toolSummary)
        )
    }

    func collapsedSummaryLabelContent(
        display: AgentTranscriptCollapsedSummaryDisplay
    ) -> some View {
        collapsedSummaryCard {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    collapsedSummaryTitleRow(title: display.title, count: display.count)
                    if display.narrationText != nil, let toolGroupText = display.toolGroupText {
                        Text(toolGroupText)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    collapsedSummaryStatusDot(status: display.status)
                    Spacer(minLength: 0)
                }

                HStack(spacing: 6) {
                    if let narration = display.narrationText {
                        Text(narration)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else if let detailText = display.detailText {
                        Text(detailText)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    @ViewBuilder
    func collapsedSummaryTitleRow(title: String, count: Int?) -> some View {
        Text(title)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
        if let count, count > 0 {
            collapsedSummaryCountBadge(count)
        }
    }

    func collapsedSummaryCountBadge(_ count: Int) -> some View {
        Text("\(count)")
            .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .semibold))
            .foregroundColor(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.08))
            .cornerRadius(4)
    }

    func collapsedSummaryStatus(for toolSummary: AgentTranscriptClusterSummary?) -> AgentTranscriptCollapsedSummaryStatus {
        guard let toolSummary else { return .neutral }
        if toolSummary.containsFailure { return .failure }
        if toolSummary.containsWarning { return .warning }
        if toolSummary.containsRunningWork { return .running }
        return .neutral
    }

    @ViewBuilder
    func collapsedSummaryStatusDot(status: AgentTranscriptCollapsedSummaryStatus) -> some View {
        switch status {
        case .failure:
            StatusDot(status: .failure, size: 6)
        case .warning:
            StatusDot(status: .warning, size: 6)
        case .running:
            StatusDot(status: .running, size: 6)
        case .neutral:
            EmptyView()
        }
    }

    func collapsedSummaryInlineDetailText(
        narration: String?,
        toolSummary: AgentTranscriptClusterSummary?,
        fallbackText: String?
    ) -> String? {
        let parts = [
            narration,
            collapsedSummaryToolGroupText(toolSummary: toolSummary),
            fallbackText
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return Array(parts.prefix(2)).joined(separator: " • ")
    }

    func collapsedSummaryToolGroupText(toolSummary: AgentTranscriptClusterSummary?) -> String? {
        guard let toolSummary else { return nil }
        let labels = toolSummary.toolGroups.map(\.label).filter { !$0.isEmpty }
        guard !labels.isEmpty else { return nil }
        return labels.joined(separator: ", ")
    }

    func transcriptBlockContent(block: AgentTranscriptRenderBlock, renderContext: TranscriptRenderContext) -> some View {
        let transcript = transcriptSnapshot
        let runInteraction = runInteractionSnapshot
        let lockTargetID = transcript.presentation.metadata.dynamicSummaryLockTargetTurnID
        return TranscriptRowStack(rows: block.rows, spacing: 6) { item in
            transcriptRowView(
                item: item,
                block: block,
                renderContext: renderContext,
                autoExpandEnabled: toolCardAutoExpandEnabled(for: item, in: block, lockTargetID: lockTargetID),
                transcript: transcript,
                runInteraction: runInteraction
            )
        }
    }

    func expandedGroupedContent(
        entries: [AgentTranscriptRenderEntries.GroupEntry], renderContext: TranscriptRenderContext
    ) -> some View {
        let transcript = transcriptSnapshot
        let runInteraction = runInteractionSnapshot
        let lockTargetID = transcript.presentation.metadata.dynamicSummaryLockTargetTurnID
        return TranscriptRowStack(rows: entries, spacing: 0) { entry in
            VStack(alignment: .leading, spacing: 0) {
                switch entry.content {
                case let .header(section):
                    groupedHistorySectionHeader(section)
                case let .row(block, item):
                    transcriptRowView(
                        item: item, block: block, renderContext: renderContext,
                        autoExpandEnabled: toolCardAutoExpandEnabled(for: item, in: block, lockTargetID: lockTargetID),
                        transcript: transcript, runInteraction: runInteraction
                    )
                }
            }
            .padding(.top, entry.spacingBefore)
        }
        .padding(.bottom, 2)
    }

    func groupedHistorySectionHeader(_ section: AgentTranscriptGroupedSection) -> some View {
        HStack(spacing: 5) {
            if let icon = section.icon {
                Image(systemName: icon)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
            if let title = section.title {
                Text(title)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            if let summary = section.clusterSummary, summary.toolCount > 0 {
                Text("\(summary.toolCount)")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.10))
                    .cornerRadius(3)
            }
            // Inline tool chips in section header
            if let toolGroups = section.clusterSummary?.toolGroups, !toolGroups.isEmpty {
                Text("·")
                    .font(.system(size: 8))
                    .foregroundStyle(.quaternary)
                clusterToolChips(groups: toolGroups)
            }
            Spacer(minLength: 0)
        }
    }

    func clusterToolChips(groups: [ClusterToolGroup]) -> some View {
        AgentTranscriptClusterToolChipsView(groups: groups, fontPreset: fontPreset)
    }

    func clusterSummaryTitle(for block: AgentTranscriptRenderBlock) -> String {
        summaryTitle(for: block.clusterSummary, fallbackCount: block.rows.count)
    }

    func groupedSummaryTitle(summary: AgentTranscriptGroupedHistorySummary?) -> String {
        guard let summary else { return "Earlier activity" }
        return AgentTranscriptSummaryTextFormatter.summaryTitle(
            for: summary.toolSummary,
            fallbackCount: summary.hiddenToolCardCount
        )
    }

    func groupedSummaryFallbackText(summary: AgentTranscriptGroupedHistorySummary?) -> String? {
        guard let summary else { return nil }
        let subtitle = AgentTranscriptSummaryTextFormatter.groupedSummarySubtitle(summary: summary)
        return subtitle.isEmpty ? nil : subtitle
    }

    func collapsedInlineNarrationText(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    func collapsedSummaryCard(@ViewBuilder content: () -> some View) -> some View {
        AgentTranscriptCollapsedSummaryCard(content: content())
    }

    func summaryTitle(for summary: AgentTranscriptClusterSummary?, fallbackCount: Int) -> String {
        AgentTranscriptSummaryTextFormatter.summaryTitle(for: summary, fallbackCount: fallbackCount)
    }
}

private struct AgentTranscriptRowRunContext {
    let isRunning: Bool
    let activeRunID: UUID?
    let latestUserSequenceIndex: Int?
    let handoffDefaults: AgentRowHandoffDefaults?

    init(from runInteraction: AgentRunInteractionUISnapshot) {
        isRunning = runInteraction.runState == .running
        activeRunID = runInteraction.activeRunID
        latestUserSequenceIndex = runInteraction.latestUserSequenceIndex
        handoffDefaults = AgentRowHandoffDefaults(from: runInteraction)
    }

    func showRunScopedToolCancel(for item: AgentChatItem, in block: AgentTranscriptRenderBlock) -> Bool {
        guard isRunning,
              activeRunID != nil,
              !block.isArchived,
              block.retentionTier == .full,
              item.kind == .toolCall
        else { return false }
        if let latestUserSequenceIndex, item.sequenceIndex > latestUserSequenceIndex {
            return true
        }
        return false
    }
}

/// Reference-boxed per-pass render inputs for `AgentTranscriptRowList`.
///
/// Keeping row-invariant snapshots and callbacks in a single lightweight class lets
/// `TranscriptRowStack`'s `ForEach` closure retain one pointer per row instead of copying
/// `AgentModeChatDetailView`'s `@State` storage, re-reading `runInteractionSnapshot`, or
/// traversing `AgentModeViewModel.sessions` on every row realization.
@MainActor
private final class AgentTranscriptRowListContext {
    let windowID: Int
    let ownerTabID: UUID?
    let ownerWorkspaceID: UUID?
    let lockTargetID: UUID?
    let renderContext: AgentModeChatDetailView.TranscriptRenderContext
    let runContext: AgentTranscriptRowRunContext
    let ephemeralToolResultPayloads: [UUID: String]
    let rawToolResultPayloadRevisionByItemID: [UUID: Int]
    let runtimeFooterByItemID: [UUID: AgentMessageRuntimeFooter]
    let activeBashLiveExecutionByItemID: [UUID: AgentModeViewModel.BashLiveExecutionState]
    let codexManagedLoginAction: CodexManagedLoginAction
    let agentModeVM: AgentModeViewModel
    let promptManager: PromptViewModel
    let contextBuilderAgentVM: ContextBuilderAgentViewModel
    let revealEntryID: AgentTranscriptRenderEntries.Entry.ID?
    let revealWitnessID: UUID?
    let revealRevision: Int
    let onWitness: (TranscriptBottomRevealFrame) -> Void
    let renderBlock: (AgentTranscriptRenderEntries.Entry) -> AnyView
    let hasStressReadingProbe: Bool
    let onStressReadingFrame: (String, CGRect) -> Void

    init(
        windowID: Int,
        ownerTabID: UUID?,
        ownerWorkspaceID: UUID?,
        lockTargetID: UUID?,
        renderContext: AgentModeChatDetailView.TranscriptRenderContext,
        runContext: AgentTranscriptRowRunContext,
        ephemeralToolResultPayloads: [UUID: String],
        rawToolResultPayloadRevisionByItemID: [UUID: Int],
        runtimeFooterByItemID: [UUID: AgentMessageRuntimeFooter],
        activeBashLiveExecutionByItemID: [UUID: AgentModeViewModel.BashLiveExecutionState],
        codexManagedLoginAction: CodexManagedLoginAction,
        agentModeVM: AgentModeViewModel,
        promptManager: PromptViewModel,
        contextBuilderAgentVM: ContextBuilderAgentViewModel,
        revealEntryID: AgentTranscriptRenderEntries.Entry.ID?,
        revealWitnessID: UUID?,
        revealRevision: Int,
        onWitness: @escaping (TranscriptBottomRevealFrame) -> Void,
        renderBlock: @escaping (AgentTranscriptRenderEntries.Entry) -> AnyView,
        hasStressReadingProbe: Bool,
        onStressReadingFrame: @escaping (String, CGRect) -> Void
    ) {
        self.windowID = windowID
        self.ownerTabID = ownerTabID
        self.ownerWorkspaceID = ownerWorkspaceID
        self.lockTargetID = lockTargetID
        self.renderContext = renderContext
        self.runContext = runContext
        self.ephemeralToolResultPayloads = ephemeralToolResultPayloads
        self.rawToolResultPayloadRevisionByItemID = rawToolResultPayloadRevisionByItemID
        self.runtimeFooterByItemID = runtimeFooterByItemID
        self.activeBashLiveExecutionByItemID = activeBashLiveExecutionByItemID
        self.codexManagedLoginAction = codexManagedLoginAction
        self.agentModeVM = agentModeVM
        self.promptManager = promptManager
        self.contextBuilderAgentVM = contextBuilderAgentVM
        self.revealEntryID = revealEntryID
        self.revealWitnessID = revealWitnessID
        self.revealRevision = revealRevision
        self.onWitness = onWitness
        self.renderBlock = renderBlock
        self.hasStressReadingProbe = hasStressReadingProbe
        self.onStressReadingFrame = onStressReadingFrame
    }

    func makeRowView(item: AgentChatItem, block: AgentTranscriptRenderBlock) -> some View {
        let showCancel = runContext.showRunScopedToolCancel(for: item, in: block)
        let isToolRow = item.kind == .toolCall || item.kind == .toolResult
        let rawPayload: String? = if item.kind == .toolResult,
                                     !ephemeralToolResultPayloads.isEmpty,
                                     let payload = ephemeralToolResultPayloads[item.id],
                                     !payload.isEmpty
        {
            payload
        } else {
            nil
        }
        let rawPayloadRevision = item.kind == .toolResult && !rawToolResultPayloadRevisionByItemID.isEmpty
            ? (rawToolResultPayloadRevisionByItemID[item.id] ?? 0)
            : 0
        let runtimeFooter = runtimeFooterByItemID.isEmpty ? nil : runtimeFooterByItemID[item.id]
        let liveBashExecution = isToolRow && !activeBashLiveExecutionByItemID.isEmpty
            ? activeBashLiveExecutionByItemID[item.id]
            : nil
        return AgentTranscriptRow(
            inputs: .init(
                item: item,
                isMostRecentEditBubble: item.id == renderContext.mostRecentEditID,
                windowID: windowID,
                workspaceID: ownerWorkspaceID,
                tabID: ownerTabID,
                suppressAskUserTranscriptUI: renderContext.isContextBuilderQuestionActive,
                activeContextBuilderCallID: renderContext.activeContextBuilderCallID,
                activeContextBuilderResultID: renderContext.activeContextBuilderResultID,
                rawToolResultPayload: rawPayload,
                rawToolResultPayloadRenderRevision: rawPayloadRevision,
                cancelRunID: showCancel ? runContext.activeRunID : nil,
                handoffDefaults: isToolRow ? nil : runContext.handoffDefaults,
                runtimeFooter: runtimeFooter,
                autoExpandEnabled: AgentModeChatDetailView.toolCardAutoExpandEnabled(for: block, lockTargetID: lockTargetID),
                liveBashExecution: liveBashExecution,
                approvalVisible: renderContext.interactionBlockerVisible
            ),
            agentModeVM: agentModeVM,
            promptManager: promptManager,
            contextBuilderAgentVM: contextBuilderAgentVM,
            codexManagedLoginAction: item.kind == .error && CodexManagedAuthRecoveryClassifier.preservesAsUserFacingGuidance(item.text) ? codexManagedLoginAction : nil
        )
        .equatable()
        .id(item.id)
    }
}

@MainActor
private struct AgentTranscriptRowList: View {
    let entries: [AgentTranscriptRenderEntries.Entry]
    let measureTail: Bool
    let context: AgentTranscriptRowListContext

    var body: some View {
        let rowContext = context
        TranscriptRowStack(rows: entries, spacing: 12, measureTail: measureTail) { entry in
            #if DEBUG
                let _ = entry.isFirstInBlock ? AgentTranscriptTailRenderProbe.sink?(.block(entry.block.id)) : nil
            #endif
            VStack(alignment: .leading, spacing: 0) {
                if let item = entry.item, let assistantChunk = entry.assistantChunk {
                    let isLast = assistantChunk.isLastChunk
                    AgentAssistantChunkRow(
                        inputs: .init(
                            itemID: item.id,
                            tabID: rowContext.ownerTabID,
                            windowID: rowContext.windowID,
                            chunk: assistantChunk,
                            isStreamingTail: isLast && item.isStreaming,
                            footerCopyText: isLast ? item.text : "",
                            footerTimestamp: isLast ? item.timestamp : nil,
                            footerRuntimeFooter: isLast && !rowContext.runtimeFooterByItemID.isEmpty
                                ? rowContext.runtimeFooterByItemID[item.id]
                                : nil,
                            footerHandoffDefaults: isLast ? rowContext.runContext.handoffDefaults : nil
                        ),
                        agentModeVM: rowContext.agentModeVM,
                        promptManager: rowContext.promptManager
                    )
                    .equatable()
                } else if let item = entry.item {
                    rowContext.makeRowView(item: item, block: entry.block)
                } else {
                    rowContext.renderBlock(entry)
                }
            }
            .padding(.top, entry.assistantChunk.map { $0.isFirstChunk ? (entry.isFirstInBlock ? 0 : -4) : -12 } ?? (entry.isFirstInBlock ? 0 : -4))
            .modifier(TranscriptBottomRevealWitness(
                requestID: rowContext.revealEntryID == entry.id ? rowContext.revealWitnessID : nil,
                presentationRevision: rowContext.revealEntryID == entry.id ? rowContext.revealRevision : 0,
                onWitness: rowContext.onWitness
            ))
            .id(AgentModeChatDetailView.bottomRevealScrollID(for: entry))
            #if DEBUG
                .modifier(AgentChatStressReadingProbeModifier(
                    isEnabled: entry.isFirstInBlock && rowContext.hasStressReadingProbe,
                    blockID: entry.block.id,
                    onFrameChange: rowContext.onStressReadingFrame
                ))
            #endif
        }
    }
}

private struct AgentTranscriptPendingSubmissionObserver: View {
    let composerUI: AgentComposerUIStore
    let scope: AgentModeChatDetailView.BottomRevealScope
    let present: (AgentModeChatDetailView.PendingSendReveal) -> Void

    private var pendingReveal: AgentModeChatDetailView.PendingSendReveal? {
        guard let tabID = scope.mount.tabID,
              let pending = composerUI.pendingSubmissions.values.first(where: { $0.destinationTabID == tabID }) else { return nil }
        return .init(scope: scope, submissionID: pending.id)
    }

    var body: some View {
        let reveal = pendingReveal
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .task(id: reveal) { @MainActor in
                guard let reveal else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                present(reveal)
            }
    }
}
