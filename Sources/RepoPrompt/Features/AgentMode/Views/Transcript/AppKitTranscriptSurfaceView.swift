import AppKit
import Combine
import RepoPromptAgentRuntime
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptInstrumentation
import SwiftUI

/// Standalone native AppKit virtualized transcript surface hosted inside `AgentModeChatDetailView`.
/// Reuses `AgentTranscriptRowListContext` and `AgentModeChatDetailView` row/pane builders directly
/// while keeping `NSScrollView` virtualization, exact `sizeThatFits` measurement, and per-tab live
/// instance pooling completely out of SwiftUI's `ScrollView` / `LazyVStack`.
@MainActor
struct AppKitTranscriptSurfaceView: View {
    let detail: AgentModeChatDetailView
    @ObservedObject var tabPool: AppKitTranscriptTabPool

    @Environment(\.agentWindowIsFocused) private var agentWindowIsFocused
    @Environment(\.agentSessionLinkPresentationVM) private var agentSessionLinkPresentationVM
    @Environment(\.navigateToLoadedAgentSession) private var navigateToLoadedAgentSession
    @Environment(\.handoffOmittedImageCount) private var handoffOmittedImageCount
    @Environment(\.agentModePerfRecorder) private var agentModePerfRecorder
    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    @Environment(\.colorScheme) private var colorScheme

    private var transcriptSnapshot: AgentTranscriptUISnapshot {
        detail.transcriptSnapshot
    }

    private var runInteractionSnapshot: AgentRunInteractionUISnapshot {
        detail.runInteractionSnapshot
    }

    private var activePendingSubmission: AgentComposerPendingSubmission? {
        guard let tabID = detail.currentTabID else { return nil }
        return detail.agentModeVM.ui.composer.pendingSubmissions.values.first { $0.destinationTabID == tabID }
    }

    private var usesAppKitTranscriptPane: Bool {
        switch transcriptSnapshot.panePresentation {
        case .transcript, .sendingFirstMessage, .runningOrWaiting:
            true
        case .welcome, .restoring, .resolving, .unavailable, .workspaceActivationFailed:
            false
        }
    }

    private struct PresentationChangeKey: Equatable {
        let tabID: UUID?
        let revision: Int
        let isCompressedHistoryRevealed: Bool
        let isTranscriptWindowExpanded: Bool
        let visibleBlockCount: Int
        let visibleRowCount: Int
        let lastRowID: UUID?
        let lastRowTextUTF8Count: Int
    }

    private var presentationChangeKey: PresentationChangeKey {
        let presentation = transcriptSnapshot.presentation
        let lastRow = presentation.visibleRows.last
        return PresentationChangeKey(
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

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            primarySurface
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            #if DEBUG
                if let stressHarness = detail.stressHarness {
                    AgentChatStressFrameProbeView(sampler: stressHarness.frameIntervalSampler)
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            #endif

            if usesAppKitTranscriptPane {
                AgentTranscriptScrollOverlayButtons(
                    store: detail.scrollEngine.scrollOverlayButtonStore,
                    showsNavigationRail: transcriptSnapshot.showsNavigationRail,
                    composerBottomInset: detail.composerBottomInset,
                    transcriptBottomClearance: detail.transcriptBottomClearance,
                    onForceDetach: {
                        #if DEBUG
                            handleStressForceDetach()
                        #endif
                    },
                    onScrollToTop: { handleTopButtonTap() },
                    onPreviousResponse: { handlePreviousResponseTap() },
                    onNextResponse: { handleNextResponseTap() },
                    onToggleFoldAllTools: { detail.handleToggleFoldAllToolsTap() },
                    onScrollToBottom: { handleBottomButtonTap() }
                )
            }
        }
        .onAppear {
            handleAppear()
        }
        .onChange(of: detail.currentTabID) { oldTabID, newTabID in
            handleTabChange(from: oldTabID, to: newTabID)
        }
        .onChange(of: presentationChangeKey) { _, _ in
            handlePresentationChange()
        }
        .onChange(of: activePendingSubmission?.id) { _, newID in
            guard let newID, let tabID = detail.currentTabID else { return }
            if detail.lastPresentedPendingSendByTab[tabID] != newID {
                detail.lastPresentedPendingSendByTab[tabID] = newID
                tabPool.pinToLiveBottom()
                tabPool.scrollToBottom(animated: false)
                syncOverlayButtons()
            }
        }
        .onReceive(detail.agentModeVM.notificationAttention.revealRequests) { tabID in
            guard tabID == detail.currentTabID else { return }
            tabPool.scrollToBottom(animated: false)
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: AgentChatStressHarness.forceDetachRequestedNotification)) { notification in
                guard let stressHarness = detail.stressHarness, notification.object as AnyObject === stressHarness else { return }
                handleStressForceDetach()
            }
        #endif
    }

    @ViewBuilder
    private var primarySurface: some View {
        if let tabID = detail.currentTabID, usesAppKitTranscriptPane {
            let built = buildTranscriptRows(tabID: tabID)
            AppKitTranscriptView(
                tabID: tabID,
                tabPool: tabPool,
                descriptors: built.descriptors,
                bottomClearance: max(24, detail.transcriptBottomClearance + 16),
                hasLoadableOlderHistory: detail.hasLoadableOlderHistory,
                rowBuilder: built.builder,
                onMetricsChanged: { report in
                    handleMetricsChanged(report)
                },
                onRequestAutoLoadOlderHistory: {
                    handleAutoLoadOlderHistory()
                }
            )
            .accessibilityIdentifier("agentTranscript.scrollView")
        } else {
            centeredNonTranscriptPane
                .padding(.horizontal, 24)
                .padding(.bottom, max(0, detail.transcriptBottomClearance))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    @ViewBuilder
    private var centeredNonTranscriptPane: some View {
        switch transcriptSnapshot.panePresentation {
        case .welcome:
            detail.emptyStateView
        case .restoring:
            detail.restoringPaneView
        case .resolving, .sendingFirstMessage, .transcript, .runningOrWaiting:
            EmptyView()
        case let .unavailable(reason, retry):
            detail.unavailablePaneView(reason: reason, retry: retry)
        case let .workspaceActivationFailed(owner):
            detail.workspaceActivationFailureView(owner: owner)
        }
    }

    // MARK: - Lifecycle & Per-Tab State Preservation

    private func handleAppear() {
        if let tabID = detail.currentTabID {
            restorePerTabPresentationState(for: tabID)
        }
        detail.publishGroupingSnapshot()
        detail.lastSeenUserMessageID = detail.latestTranscriptUserMessageID
        detail.scrollEngine.lastHandledTranscriptPresentation = detail.transcriptPresentation
        syncOverlayButtons()
    }

    private func handleTabChange(from oldTabID: UUID?, to newTabID: UUID?) {
        if let oldTabID {
            tabPool.showCompressedHistoryByTabID[oldTabID] = detail.presentation.showCompressedHistory
            tabPool.isTranscriptWindowExpandedByTabID[oldTabID] = detail.isTranscriptWindowExpanded
        }
        if let newTabID {
            restorePerTabPresentationState(for: newTabID)
            let openTabIDs = Set(detail.agentModeVM.sessions.keys)
            tabPool.pruneClosedTabs(keeping: openTabIDs.union([newTabID]))
        }
        detail.scrollEngine.historyPrepend.reset()
        detail.lastSeenUserMessageID = detail.latestTranscriptUserMessageID
        detail.scrollEngine.lastHandledTranscriptPresentation = detail.transcriptPresentation
        detail.publishGroupingSnapshot()
        if let report = tabPool.currentMetricsReport {
            handleMetricsChanged(report)
        } else {
            syncOverlayButtons()
        }
    }

    private func restorePerTabPresentationState(for tabID: UUID) {
        let savedCompressed = tabPool.showCompressedHistoryByTabID[tabID]
            ?? detail.transcriptPresentation.isCompressedHistoryRevealed
        let savedWindowExpanded = tabPool.isTranscriptWindowExpandedByTabID[tabID]
            ?? detail.transcriptPresentation.isTranscriptWindowExpanded

        if detail.presentation.showCompressedHistory != savedCompressed {
            detail.presentation.showCompressedHistory = savedCompressed
        }
        if detail.isTranscriptWindowExpanded != savedWindowExpanded {
            detail.isTranscriptWindowExpanded = savedWindowExpanded
        }
        detail.agentModeVM.setCompressedHistoryVisibility(tabID: tabID, isRevealed: savedCompressed)
        detail.agentModeVM.setTranscriptWindowExpanded(tabID: tabID, isExpanded: savedWindowExpanded)
    }

    private func handlePresentationChange() {
        let presentation = detail.transcriptPresentation
        detail.publishGroupingSnapshot()

        let latestUserID = detail.latestTranscriptUserMessageID
        let hadNewUserMessage = latestUserID != nil && latestUserID != detail.lastSeenUserMessageID
        detail.lastSeenUserMessageID = latestUserID
        detail.scrollEngine.lastHandledTranscriptPresentation = presentation

        if hadNewUserMessage {
            tabPool.pinToLiveBottom()
            tabPool.scrollToBottom(animated: false)
        }
        syncOverlayButtons()
    }

    /// Updates only non-reactive scroll-engine fields and the leaf `scrollOverlayButtonStore` so
    /// scrolling and row measurement never invalidate `AgentModeChatDetailView` or trigger a SwiftUI
    /// re-evaluation feedback loop.
    private func handleMetricsChanged(_ report: AppKitTranscriptDocumentView.MetricsReport) {
        let metrics = report.scrollMetrics
        detail.scrollEngine.scrollMetrics = metrics
        detail.scrollEngine.attachment.isPinnedToLiveBottom = report.isFollowingLiveBottom
        detail.scrollEngine.attachment.userDetachedAutoFollow = !report.isFollowingLiveBottom
        let isNearBottom = report.isFollowingLiveBottom
            || metrics.distanceToBottom <= AgentModeChatDetailView.scrollButtonVisibilityThreshold
        detail.scrollEngine.bottomAffordance.isNearBottom = isNearBottom
        syncOverlayButtons()
    }

    private func handleAutoLoadOlderHistory() {
        guard detail.hasLoadableOlderHistory else { return }
        if detail.hasCollapsedHistoryRangeBlock {
            detail.expandTranscriptWindowIfNeeded(preservingTopAnchor: true)
        } else if detail.shouldShowStreamingHistoryIndicator {
            detail.revealCompressedHistoryIfNeeded(userInitiated: true, preservingTopAnchor: true)
        }
    }

    // MARK: - Navigation Actions

    private func handleTopButtonTap() {
        tabPool.detachFromLiveBottom()
        if detail.hasCollapsedHistoryRangeBlock {
            detail.expandTranscriptWindowIfNeeded(preservingTopAnchor: true)
        }
        if detail.shouldShowStreamingHistoryIndicator {
            detail.revealCompressedHistoryIfNeeded(userInitiated: true, preservingTopAnchor: true)
        }
        let responseIDs = detail.navigableResponseBlockIDs
        detail.scrollEngine.historyPrepend.navigationTabID = detail.currentTabID
        detail.scrollEngine.historyPrepend.navigationResponseID = responseIDs.first
        tabPool.scrollToTop(animated: true)
        syncOverlayButtons()
    }

    private func handleBottomButtonTap() {
        detail.scrollEngine.historyPrepend.navigationTabID = detail.currentTabID
        detail.scrollEngine.historyPrepend.navigationResponseID = detail.navigableResponseBlockIDs.last
        tabPool.scrollToBottom(animated: true)
        syncOverlayButtons()
    }

    private func handlePreviousResponseTap() {
        let responseIDs = detail.navigableResponseBlockIDs
        guard !responseIDs.isEmpty else { return }
        if let targetIndex = tabPool.previousResponseTargetIndex(for: responseIDs) {
            detail.scrollEngine.historyPrepend.navigationTabID = detail.currentTabID
            detail.scrollEngine.historyPrepend.navigationResponseID = responseIDs[targetIndex]
            tabPool.scrollToBlock(id: responseIDs[targetIndex], placement: .top, animated: true)
            syncOverlayButtons()
            return
        }
        if detail.hasLoadableOlderHistory {
            handleAutoLoadOlderHistory()
        } else if detail.scrollEngine.scrollMetrics.visibleMinY > 2 {
            detail.scrollEngine.historyPrepend.navigationTabID = detail.currentTabID
            detail.scrollEngine.historyPrepend.navigationResponseID = responseIDs.first
            tabPool.scrollToTop(animated: true)
            syncOverlayButtons()
        }
    }

    private func handleNextResponseTap() {
        let responseIDs = detail.navigableResponseBlockIDs
        guard !responseIDs.isEmpty else { return }
        if let targetIndex = tabPool.nextResponseTargetIndex(for: responseIDs) {
            detail.scrollEngine.historyPrepend.navigationTabID = detail.currentTabID
            detail.scrollEngine.historyPrepend.navigationResponseID = responseIDs[targetIndex]
            tabPool.scrollToBlock(id: responseIDs[targetIndex], placement: .top, animated: true)
            syncOverlayButtons()
            return
        }
        handleBottomButtonTap()
    }

    #if DEBUG
        private func handleStressForceDetach() {
            tabPool.detachFromLiveBottom()
            if let doc = tabPool.activeInstance?.documentView {
                let targetY = max(0, doc.currentVisibleMinY - 160)
                doc.restoreSavedOffset(targetY, isFollowingLiveBottom: false)
            }
            syncOverlayButtons()
        }
    #endif

    private func syncOverlayButtons() {
        let metrics = detail.scrollEngine.scrollMetrics
        let isFollowing = tabPool.isFollowingLiveBottom
        let isNearBottom = isFollowing
            || metrics.distanceToBottom <= AgentModeChatDetailView.scrollButtonVisibilityThreshold
        let showScrollToBottom = !isNearBottom
        let showScrollToTop = detail.hasLoadableOlderHistory || metrics.visibleMinY > 120
        let responseIDs = detail.navigableResponseBlockIDs
        let hasMultipleResponses = responseIDs.count >= 2
        let hasPreviousTarget = tabPool.previousResponseTargetIndex(for: responseIDs) != nil
        let hasNextTarget = tabPool.nextResponseTargetIndex(for: responseIDs) != nil
        let canHopPrevious = hasPreviousTarget
            || (hasMultipleResponses && (detail.hasLoadableOlderHistory || metrics.visibleMinY > 2))
        let canHopNext = hasNextTarget || (hasMultipleResponses && !isNearBottom)
        let hasFoldedContent = detail.hasFoldedTranscriptContent
        #if DEBUG
            let showForceDetach = detail.shouldShowStressForceDetachButton
        #else
            let showForceDetach = false
        #endif
        detail.scrollEngine.scrollOverlayButtonStore.update(
            showScrollToBottom: showScrollToBottom,
            showScrollToTop: showScrollToTop,
            canHopToPreviousResponse: canHopPrevious,
            canHopToNextResponse: canHopNext,
            hasExpandableToolContent: detail.hasExpandableToolContent || hasFoldedContent,
            areToolsBulkFolded: hasFoldedContent,
            showStressForceDetach: showForceDetach
        )
    }

    // MARK: - Memoized Row Descriptor Construction

    private struct BuiltRows {
        let descriptors: [AppKitTranscriptRowDescriptor]
        let builder: (AppKitTranscriptRowID) -> AnyView?
    }

    private func buildTranscriptRows(tabID: UUID) -> BuiltRows {
        let transcript = transcriptSnapshot
        let runInteraction = runInteractionSnapshot
        let rowListContext = detail.makeAppKitRowListContext()
        let bulkRevision = detail.transcriptUI.disclosures.revision
        let fontPresetRaw = fontPreset
        let scheme = colorScheme
        let windowFocused = agentWindowIsFocused

        let sessionID = detail.agentModeVM.sessions[tabID]?.activeAgentSessionID
        let delegationRuntime = AgentSessionLinkRuntimeBridge.shared.delegationScopes
        let requestCount = delegationRuntime.pendingRequests(forTab: tabID, sessionID: sessionID).count
        let confirmationCount = sessionID.map {
            delegationRuntime.confirmations.pendingConfirmations(forTab: tabID, sessionID: $0).count
        } ?? 0
        let hasPendingDelegation = requestCount > 0 || confirmationCount > 0
        var delegationHasher = Hasher()
        delegationHasher.combine(tabID)
        delegationHasher.combine(sessionID)
        delegationHasher.combine(requestCount)
        delegationHasher.combine(confirmationCount)
        delegationHasher.combine(fontPresetRaw)
        delegationHasher.combine(scheme)
        let delegationFingerprint = delegationHasher.finalize()

        let interactionCard = activeInteractionCardDescriptor(
            runInteraction: runInteraction,
            fontPreset: fontPresetRaw,
            colorScheme: scheme
        )
        let pendingSubmission = activePendingSubmission
        let pendingFingerprint: Int = {
            guard let pending = pendingSubmission else { return 0 }
            var hasher = Hasher()
            hasher.combine(pending.id)
            hasher.combine(pending.text.utf8.count)
            hasher.combine(pending.isChoosingWorkflow)
            hasher.combine(detail.agentModeVM.ui.composer.props.isRoutingFreshTask)
            hasher.combine(fontPresetRaw)
            hasher.combine(scheme)
            return hasher.finalize()
        }()

        let showsHistoryBanner = detail.shouldShowStreamingHistoryIndicator
        let showsHistoryStartDivider = !showsHistoryBanner && detail.shouldShowBeginningOfRetainedHistoryIndicator
        let showsRunningIndicator = detail.shouldShowRunningIndicator

        let cacheKey = AppKitTranscriptTabPool.DescriptorCacheKey(
            tabID: tabID,
            panePresentationHash: transcript.panePresentation == .transcript ? 1 : 0,
            presentationRevision: transcript.presentationRevision,
            bulkDisclosureRevision: bulkRevision,
            fontPresetRaw: fontPresetRaw.rawValue,
            isDarkScheme: scheme == .dark,
            windowFocused: windowFocused,
            showsHistoryBanner: showsHistoryBanner,
            archivedBlockCount: transcript.presentation.archivedHistoryState.blockCount,
            showsHistoryStartDivider: showsHistoryStartDivider,
            showsRunningIndicator: showsRunningIndicator,
            runningStatusText: runInteraction.runningStatusText,
            activeRunStartedAt: runInteraction.activeAgentRunStartedAt,
            delegationFingerprint: delegationFingerprint,
            interactionCardFingerprint: interactionCard?.contentFingerprint ?? 0,
            pendingSubmissionFingerprint: pendingFingerprint
        )

        let descriptors: [AppKitTranscriptRowDescriptor]
        let entryByID: [AppKitTranscriptRowID: AgentTranscriptRenderEntries.Entry]

        if let cached = tabPool.cachedDescriptors(for: tabID, matching: cacheKey) {
            descriptors = cached.descriptors
            entryByID = cached.entryByID
        } else {
            let entries = transcript.renderEntries?.entries ?? []
            var builtDescriptors: [AppKitTranscriptRowDescriptor] = []
            builtDescriptors.reserveCapacity(entries.count + 6)
            var builtEntries: [AppKitTranscriptRowID: AgentTranscriptRenderEntries.Entry] = [:]
            builtEntries.reserveCapacity(entries.count)

            if showsHistoryBanner {
                var hasher = Hasher()
                hasher.combine(transcript.presentation.archivedHistoryState.blockCount)
                hasher.combine(fontPresetRaw)
                hasher.combine(scheme)
                builtDescriptors.append(.init(
                    id: .historyBanner,
                    blockID: nil,
                    topSpacing: 0,
                    estimatedHeight: 44,
                    contentFingerprint: hasher.finalize()
                ))
            } else if showsHistoryStartDivider {
                var hasher = Hasher()
                hasher.combine(fontPresetRaw)
                hasher.combine(scheme)
                builtDescriptors.append(.init(
                    id: .historyStartDivider,
                    blockID: nil,
                    topSpacing: 0,
                    estimatedHeight: 32,
                    contentFingerprint: hasher.finalize()
                ))
            }

            if transcript.panePresentation == .transcript {
                for entry in entries {
                    let rowID = AppKitTranscriptRowID.entry(entry.id)
                    builtEntries[rowID] = entry
                    let topSpacing: CGFloat = if let chunk = entry.assistantChunk {
                        chunk.isFirstChunk ? (entry.isFirstInBlock ? 12 : 8) : 0
                    } else {
                        entry.isFirstInBlock ? 12 : 8
                    }
                    let fingerprint = rowFingerprint(
                        for: entry,
                        rowListContext: rowListContext,
                        transcript: transcript,
                        bulkRevision: bulkRevision,
                        fontPreset: fontPresetRaw,
                        colorScheme: scheme,
                        windowFocused: windowFocused
                    )
                    builtDescriptors.append(.init(
                        id: rowID,
                        blockID: entry.block.id,
                        topSpacing: topSpacing,
                        estimatedHeight: estimatedHeight(for: entry),
                        contentFingerprint: fingerprint
                    ))
                }
            }

            if showsRunningIndicator {
                var hasher = Hasher()
                hasher.combine(runInteraction.runState)
                hasher.combine(runInteraction.runningStatusText)
                hasher.combine(runInteraction.activeAgentRunStartedAt)
                hasher.combine(windowFocused)
                hasher.combine(fontPresetRaw)
                hasher.combine(scheme)
                builtDescriptors.append(.init(
                    id: .runningIndicator,
                    blockID: nil,
                    topSpacing: 12,
                    estimatedHeight: detail.runningIndicatorReservedHeight,
                    contentFingerprint: hasher.finalize()
                ))
            }

            builtDescriptors.append(.init(
                id: .delegationApproval,
                blockID: nil,
                topSpacing: hasPendingDelegation ? 12 : 0,
                estimatedHeight: hasPendingDelegation ? 140 : 0,
                contentFingerprint: delegationFingerprint
            ))

            if let card = interactionCard {
                builtDescriptors.append(card)
            }

            if let pending = pendingSubmission {
                builtDescriptors.append(.init(
                    id: .pendingSubmission(pending.id),
                    blockID: nil,
                    topSpacing: 12,
                    estimatedHeight: 84,
                    contentFingerprint: pendingFingerprint
                ))
            }

            tabPool.storeCachedDescriptors(
                .init(key: cacheKey, descriptors: builtDescriptors, entryByID: builtEntries),
                for: tabID
            )
            descriptors = builtDescriptors
            entryByID = builtEntries
        }

        let env = TranscriptRowEnvironmentSnapshot(
            agentWindowIsFocused: windowFocused,
            agentSessionLinkPresentationVM: agentSessionLinkPresentationVM,
            navigateToLoadedAgentSession: navigateToLoadedAgentSession,
            handoffOmittedImageCount: handoffOmittedImageCount,
            bulkToolDisclosureRevision: bulkRevision,
            perfRecorder: agentModePerfRecorder,
            fontPreset: fontPresetRaw
        )
        let capturedDetail = detail

        let builder: (AppKitTranscriptRowID) -> AnyView? = { rowID in
            let view: AnyView?
            switch rowID {
            case .historyBanner:
                view = AnyView(capturedDetail.streamingHistoryIndicator)
            case .historyStartDivider:
                view = AnyView(capturedDetail.beginningOfRetainedHistoryIndicator)
            case .entry:
                guard let entry = entryByID[rowID] else { return nil }
                view = AnyView(Self.makeEntryView(entry: entry, context: rowListContext, detail: capturedDetail))
            case .runningIndicator:
                view = AnyView(capturedDetail.runningIndicator)
            case .delegationApproval:
                view = AnyView(
                    DelegationApprovalSlot(
                        windowID: capturedDetail.windowID,
                        tabID: capturedDetail.currentTabID,
                        sessionID: capturedDetail.currentTabID.flatMap { capturedDetail.agentModeVM.sessions[$0]?.activeAgentSessionID },
                        runtime: AgentSessionLinkRuntimeBridge.shared.delegationScopes
                    )
                )
            case .interactionCard:
                view = AnyView(capturedDetail.activeInteractionCardView)
            case .pendingSubmission:
                view = AnyView(
                    AgentPendingComposerSubmissionView(composerUI: capturedDetail.agentModeVM.ui.composer, tabID: capturedDetail.currentTabID) { id in
                        Task { await capturedDetail.agentModeVM.cancelPresentedComposerSubmission(id: id) }
                    }
                )
            }
            return view.map { AnyView($0.modifier(TranscriptRowEnvironmentModifier(env: env))) }
        }

        return BuiltRows(descriptors: descriptors, builder: builder)
    }

    @ViewBuilder
    private static func makeEntryView(
        entry: AgentTranscriptRenderEntries.Entry,
        context: AgentTranscriptRowListContext,
        detail: AgentModeChatDetailView
    ) -> some View {
        if let item = entry.item, let assistantChunk = entry.assistantChunk {
            let isLast = assistantChunk.isLastChunk
            AgentAssistantChunkRow(
                inputs: .init(
                    itemID: item.id,
                    tabID: context.ownerTabID,
                    windowID: context.windowID,
                    chunk: assistantChunk,
                    isStreamingTail: isLast && item.isStreaming,
                    footerCopyText: isLast ? item.text : "",
                    footerTimestamp: isLast ? item.timestamp : nil,
                    footerRuntimeFooter: isLast && !context.runtimeFooterByItemID.isEmpty
                        ? context.runtimeFooterByItemID[item.id]
                        : nil,
                    footerHandoffDefaults: isLast ? context.runContext.handoffDefaults : nil
                ),
                agentModeVM: context.agentModeVM,
                promptManager: context.promptManager
            )
            .equatable()
        } else if let item = entry.item {
            context.makeRowView(item: item, block: entry.block)
        } else {
            detail.transcriptBlockView(entry: entry, context: context)
        }
    }

    private func estimatedHeight(for entry: AgentTranscriptRenderEntries.Entry) -> CGFloat {
        if let item = entry.item {
            if let chunk = entry.assistantChunk {
                let bytes = max(1, chunk.slice.endUTF8 - chunk.slice.startUTF8)
                let lineEstimate = max(2, bytes / 68)
                return min(460, max(72, CGFloat(lineEstimate) * 20 + (chunk.isLastChunk ? 42 : 20)))
            }
            switch item.kind {
            case .user:
                let lineEstimate = max(1, item.text.utf8.count / 52)
                return min(340, max(64, CGFloat(lineEstimate) * 20 + 40))
            case .assistant, .assistantInline:
                let lineEstimate = max(2, item.text.utf8.count / 68)
                return min(480, max(84, CGFloat(lineEstimate) * 20 + 42))
            case .toolCall, .toolResult:
                return 64
            case .system, .error, .thinking:
                return 60
            }
        }
        switch entry.block.kind {
        case .activityCluster, .groupedHistory:
            return detail.isTranscriptBlockExpanded(entry.block) ? 260 : 60
        case .collapsedHistoryRange:
            return 56
        default:
            return 96
        }
    }

    /// O(1) per historical row: never scans megabytes of completed transcript text on the MainActor.
    /// Streaming items include full slice/text sensitivity so live edits update immediately.
    private func rowFingerprint(
        for entry: AgentTranscriptRenderEntries.Entry,
        rowListContext: AgentTranscriptRowListContext,
        transcript: AgentTranscriptUISnapshot,
        bulkRevision: UInt64,
        fontPreset: FontScalePreset,
        colorScheme: ColorScheme,
        windowFocused: Bool
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(fontPreset)
        hasher.combine(colorScheme)
        hasher.combine(bulkRevision)
        if let item = entry.item, let chunk = entry.assistantChunk {
            hasher.combine(item.id)
            hasher.combine(chunk.slice.startUTF8)
            hasher.combine(chunk.slice.endUTF8)
            hasher.combine(chunk.isFirstChunk)
            hasher.combine(chunk.isLastChunk)
            hasher.combine(chunk.isLastChunk && item.isStreaming)
            if item.isStreaming {
                Self.combineUTF8Slice(
                    of: item.text,
                    startUTF8: chunk.slice.startUTF8,
                    endUTF8: chunk.slice.endUTF8,
                    into: &hasher
                )
            } else {
                Self.combineBoundedText(item.text, into: &hasher)
            }
            if chunk.isLastChunk {
                hasher.combine(item.text.utf8.count)
                hasher.combine(item.reasoning?.utf8.count ?? -1)
                Self.combineRuntimeFooter(transcript.runtimeFooterByItemID[item.id], into: &hasher)
                hasher.combine(rowListContext.runContext.handoffDefaults != nil)
                hasher.combine(windowFocused)
            }
        } else if let item = entry.item {
            hasher.combine(item.id)
            hasher.combine(item.kind)
            if item.isStreaming {
                hasher.combine(item.text)
            } else {
                Self.combineBoundedText(item.text, into: &hasher)
            }
            hasher.combine(item.reasoning?.utf8.count ?? -1)
            hasher.combine(item.isStreaming)
            hasher.combine(item.toolIsError)
            hasher.combine(item.toolResultJSON?.utf8.count ?? -1)
            hasher.combine(item.toolArgsJSON?.utf8.count ?? -1)
            hasher.combine(transcript.presentation.rawToolResultPayloadRenderRevisionByItemID[item.id] ?? 0)
            Self.combineBashLiveExecution(transcript.activeBashLiveExecutionByItemID[item.id], into: &hasher)
            Self.combineRuntimeFooter(transcript.runtimeFooterByItemID[item.id], into: &hasher)
            hasher.combine(item.id == rowListContext.renderContext.mostRecentEditID)
            hasher.combine(item.id == rowListContext.renderContext.activeContextBuilderCallID)
            hasher.combine(item.id == rowListContext.renderContext.activeContextBuilderResultID)
            hasher.combine(rowListContext.renderContext.isContextBuilderQuestionActive)
            hasher.combine(rowListContext.renderContext.interactionBlockerVisible)
            hasher.combine(rowListContext.runContext.showRunScopedToolCancel(for: item, in: entry.block))
            hasher.combine(rowListContext.runContext.handoffDefaults != nil)
            hasher.combine(windowFocused)
        } else {
            hasher.combine(entry.block.id)
            hasher.combine(entry.block.kind)
            hasher.combine(entry.block.rows.count)
            hasher.combine(entry.groupedChildren.count)
            hasher.combine(entry.block.collapsedHistoryRange?.hiddenTurnCount ?? 0)
            hasher.combine(entry.block.clusterSummary?.toolCount ?? 0)
            hasher.combine(entry.block.clusterSummary?.containsRunningWork ?? false)
            hasher.combine(entry.block.clusterSummary?.containsFailure ?? false)
            let isExpanded = detail.isTranscriptBlockExpanded(entry.block)
            hasher.combine(isExpanded)
            if isExpanded {
                hasher.combine(transcript.presentationRevision)
            }
        }
        return hasher.finalize()
    }

    private static func combineUTF8Slice(
        of text: String,
        startUTF8: Int,
        endUTF8: Int,
        into hasher: inout Hasher
    ) {
        let utf8 = text.utf8
        let clampedStart = max(0, min(startUTF8, utf8.count))
        let clampedEnd = max(clampedStart, min(endUTF8, utf8.count))
        let startIndex = utf8.index(utf8.startIndex, offsetBy: clampedStart)
        let endIndex = utf8.index(utf8.startIndex, offsetBy: clampedEnd)
        hasher.combine(clampedEnd - clampedStart)
        if let slice = String(utf8[startIndex ..< endIndex]) {
            hasher.combine(slice)
        } else {
            hasher.combine(text.utf8.count)
        }
    }

    private static func combineBoundedText(_ text: String, into hasher: inout Hasher) {
        let count = text.utf8.count
        hasher.combine(count)
        if count <= 128 {
            hasher.combine(text)
        } else {
            hasher.combine(text.prefix(48))
            hasher.combine(text.suffix(48))
        }
    }

    private static func combineRuntimeFooter(_ footer: AgentMessageRuntimeFooter?, into hasher: inout Hasher) {
        guard let footer else {
            hasher.combine(false)
            return
        }
        hasher.combine(true)
        hasher.combine(footer.itemID)
        hasher.combine(footer.anchorDate)
        hasher.combine(footer.completedDate)
        hasher.combine(footer.statusText)
    }

    private static func combineBashLiveExecution(_ state: AgentBashLiveExecutionState?, into hasher: inout Hasher) {
        guard let state else {
            hasher.combine(false)
            return
        }
        hasher.combine(true)
        hasher.combine(state.executionKey)
        hasher.combine(state.statusWord)
        hasher.combine(state.exitCode)
        hasher.combine(state.output?.utf8.count ?? -1)
        hasher.combine(state.isSummaryOnly)
        hasher.combine(state.lastSignalAt)
    }

    private func activeInteractionCardDescriptor(
        runInteraction: AgentRunInteractionUISnapshot,
        fontPreset: FontScalePreset,
        colorScheme: ColorScheme
    ) -> AppKitTranscriptRowDescriptor? {
        var hasher = Hasher()
        hasher.combine(fontPreset)
        hasher.combine(colorScheme)

        if let request = runInteraction.pendingCodexHookReview {
            hasher.combine(request.id)
            return .init(id: .interactionCard("codexHook:\(request.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 200, contentFingerprint: hasher.finalize())
        }
        if let review = runInteraction.pendingApplyEditsReview {
            hasher.combine(review.id)
            return .init(id: .interactionCard("applyEdits:\(review.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 220, contentFingerprint: hasher.finalize())
        }
        if let mergeReview = runInteraction.pendingWorktreeMergeReview {
            hasher.combine(mergeReview.id)
            return .init(id: .interactionCard("worktreeMerge:\(mergeReview.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 220, contentFingerprint: hasher.finalize())
        }
        if let approval = runInteraction.pendingApproval {
            hasher.combine(approval.id)
            return .init(id: .interactionCard("approval:\(approval.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 180, contentFingerprint: hasher.finalize())
        }
        if let request = runInteraction.pendingPermissionsRequest {
            hasher.combine(request.id)
            return .init(id: .interactionCard("permissions:\(request.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 180, contentFingerprint: hasher.finalize())
        }
        if let request = runInteraction.pendingMCPElicitationRequest {
            hasher.combine(request.id)
            return .init(id: .interactionCard("mcpElicitation:\(request.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 200, contentFingerprint: hasher.finalize())
        }
        if let request = runInteraction.pendingUserInputRequest {
            hasher.combine(request.id)
            return .init(id: .interactionCard("userInput:\(request.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 220, contentFingerprint: hasher.finalize())
        }
        if let pendingAskUser = runInteraction.pendingAskUser {
            hasher.combine(pendingAskUser.interaction.id)
            hasher.combine(pendingAskUser.currentQuestionIndex)
            hasher.combine(pendingAskUser.draftsByQuestionID)
            return .init(id: .interactionCard("askUser:\(pendingAskUser.interaction.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 240, contentFingerprint: hasher.finalize())
        }
        if let conflict = runInteraction.activeWorktreeMergeConflict {
            hasher.combine(conflict.id)
            return .init(id: .interactionCard("mergeConflict:\(conflict.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 180, contentFingerprint: hasher.finalize())
        }
        return nil
    }
}

private struct TranscriptRowEnvironmentSnapshot {
    let agentWindowIsFocused: Bool
    let agentSessionLinkPresentationVM: AgentModeViewModel?
    let navigateToLoadedAgentSession: @MainActor (UUID) async -> Void
    let handoffOmittedImageCount: Binding<Int>
    let bulkToolDisclosureRevision: UInt64
    let perfRecorder: any AgentModePerfRecording
    let fontPreset: FontScalePreset
}

private struct TranscriptRowEnvironmentModifier: ViewModifier {
    let env: TranscriptRowEnvironmentSnapshot

    func body(content: Content) -> some View {
        content
            .environment(\.agentWindowIsFocused, env.agentWindowIsFocused)
            .environment(\.agentSessionLinkPresentationVM, env.agentSessionLinkPresentationVM)
            .environment(\.navigateToLoadedAgentSession, env.navigateToLoadedAgentSession)
            .environment(\.handoffOmittedImageCount, env.handoffOmittedImageCount)
            .environment(\.agentTranscriptBulkToolDisclosureRevision, env.bulkToolDisclosureRevision)
            .environment(\.agentModePerfRecorder, env.perfRecorder)
            .environment(\.repoPromptFontScalePreset, env.fontPreset)
            .messageTimestampEnvironment()
    }
}
