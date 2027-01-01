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

    struct PresentationChangeKey: Equatable {
        let tabID: UUID?
        let history: AppKitTranscriptTabPool.PresentationIdentity?
        let latestUserID: UUID?
        let revision: Int
        let isCompressedHistoryRevealed: Bool
        let isTranscriptWindowExpanded: Bool
        let visibleBlockCount: Int
        let visibleRowCount: Int
        let lastRowID: UUID?
        let lastRowTextUTF8Count: Int

        func hasNewUserTurn(since previous: Self) -> Bool {
            history != nil && history == previous.history && tabID == previous.tabID
                && latestUserID != nil && latestUserID != previous.latestUserID
        }
    }

    private var presentationChangeKey: PresentationChangeKey {
        let presentation = transcriptSnapshot.presentation
        let lastRow = presentation.visibleRows.last
        return PresentationChangeKey(
            tabID: presentation.tabID,
            history: transcriptSnapshot.panePresentation == .transcript ? .init(
                scope: transcriptSnapshot.paneTarget.scope,
                sessionID: presentation.tabID.flatMap { detail.agentModeVM.sessions[$0]?.activeAgentSessionID }
            ) : nil,
            latestUserID: detail.latestTranscriptUserMessageID,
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
        .onDisappear { tabPool.releaseLiveViews() }
        .onChange(of: detail.currentTabID) { oldTabID, newTabID in
            handleTabChange(from: oldTabID, to: newTabID)
        }
        .onChange(of: presentationChangeKey) { previous, current in
            handlePresentationChange(from: previous, to: current)
        }
        .onReceive(detail.agentModeVM.notificationAttention.revealRequests) { tabID in
            guard tabID == detail.currentTabID, let identity = presentationChangeKey.history else { return }
            tabPool.activeHistory(tabID: tabID, identity: identity)?.scrollToBottom(animated: false)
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
            let pending = activePendingSubmission.map {
                AgentModeChatDetailView.PendingSendReveal(scope: detail.bottomRevealScope, submissionID: $0.id)
            }
            AppKitTranscriptView(
                tabID: tabID,
                tabPool: tabPool,
                identity: built.identity,
                presentingHistory: transcriptSnapshot.panePresentation == .transcript,
                renderRevision: built.revision,
                descriptors: built.descriptors,
                bottomClearance: max(24, detail.transcriptBottomClearance + 16),
                hasLoadableOlderHistory: detail.hasLoadableOlderHistory,
                rowBuilder: built.builder,
                onDocumentUpdated: {
                    guard let pending else { return }
                    tabPool.revealPendingSend(
                        pending,
                        identity: built.identity,
                        currentScope: detail.bottomRevealScope,
                        activeTabID: detail.agentModeVM.currentTabID,
                        destinationTabID: detail.agentModeVM.ui.composer.pendingSubmissions[pending.submissionID]?.destinationTabID
                    )
                },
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
        guard transcriptSnapshot.panePresentation == .transcript, transcriptSnapshot.presentation.tabID == tabID else { return }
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

    private func handlePresentationChange(from previous: PresentationChangeKey, to current: PresentationChangeKey) {
        let presentation = detail.transcriptPresentation
        if current.history != nil, current.history != previous.history || current.tabID != previous.tabID {
            // A new writer can occupy the same tab. Adopt its projection before
            // deciding if older history is already expanded.
            detail.presentation.showCompressedHistory = current.isCompressedHistoryRevealed
            detail.isTranscriptWindowExpanded = current.isTranscriptWindowExpanded
            detail.scrollEngine.historyPrepend.reset()
        }
        detail.publishGroupingSnapshot()

        let hadNewUserMessage = current.hasNewUserTurn(since: previous)
        detail.lastSeenUserMessageID = current.latestUserID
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
        detail.loadOlderHistoryPreservingAnchor()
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
        let showScrollToBottom = !isFollowing
        let showScrollToTop = detail.hasLoadableOlderHistory || metrics.visibleMinY > AppKitTranscriptLayoutMetrics.scrollToTopVisibilityThreshold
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
        let identity: AppKitTranscriptTabPool.PresentationIdentity
        let revision: UUID
        let descriptors: [AppKitTranscriptRowDescriptor]
        let builder: (AppKitTranscriptRowID) -> AnyView?
    }

    private func buildTranscriptRows(tabID: UUID) -> BuiltRows {
        let transcript = transcriptSnapshot
        let runInteraction = runInteractionSnapshot
        let rowListContext = detail.makeTranscriptRowListContext(blocks: detail.visibleTranscriptBlocks)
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
        let pendingSubmission = activePendingSubmission

        let showsHistoryBanner = detail.shouldShowStreamingHistoryIndicator
        let showsHistoryStartDivider = !showsHistoryBanner && detail.shouldShowBeginningOfRetainedHistoryIndicator
        let showsRunningIndicator = detail.shouldShowRunningIndicator

        let identity = AppKitTranscriptTabPool.PresentationIdentity(scope: transcript.paneTarget.scope, sessionID: sessionID)
        let cacheKey = AppKitTranscriptTabPool.DescriptorCacheKey(
            tabID: tabID,
            transcript: transcript,
            interaction: runInteraction,
            renderContext: rowListContext.renderContext,
            submission: pendingSubmission,
            isRoutingFreshTask: detail.agentModeVM.ui.composer.props.isRoutingFreshTask,
            identity: identity,
            bulkDisclosureRevision: bulkRevision,
            fontPresetRaw: fontPresetRaw.rawValue,
            isDarkScheme: scheme == .dark,
            windowFocused: windowFocused,
            showsHistoryBanner: showsHistoryBanner,
            archivedBlockCount: transcript.presentation.archivedHistoryState.blockCount,
            showsHistoryStartDivider: showsHistoryStartDivider,
            showsRunningIndicator: showsRunningIndicator,
            delegationRequests: requestCount,
            delegationConfirmations: confirmationCount
        )

        let revision: UUID
        let descriptors: [AppKitTranscriptRowDescriptor]
        let entryByID: [AppKitTranscriptRowID: AgentTranscriptRenderEntries.Entry]

        if let cached = tabPool.cachedDescriptors(for: tabID, matching: cacheKey) {
            revision = cached.revision
            descriptors = cached.descriptors
            entryByID = cached.entryByID
        } else {
            let entries = transcript.renderEntries?.entries ?? []
            var builtDescriptors: [AppKitTranscriptRowDescriptor] = []
            builtDescriptors.reserveCapacity(entries.count + 6)
            var builtEntries: [AppKitTranscriptRowID: AgentTranscriptRenderEntries.Entry] = [:]
            builtEntries.reserveCapacity(entries.count)

            if showsHistoryBanner {
                builtDescriptors.append(.init(
                    id: .historyBanner,
                    blockID: nil,
                    topSpacing: 0,
                    estimatedHeight: 44
                ))
            } else if showsHistoryStartDivider {
                builtDescriptors.append(.init(
                    id: .historyStartDivider,
                    blockID: nil,
                    topSpacing: 0,
                    estimatedHeight: 32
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
                    builtDescriptors.append(.init(
                        id: rowID,
                        blockID: entry.block.id,
                        topSpacing: topSpacing,
                        estimatedHeight: estimatedHeight(for: entry)
                    ))
                }
            }

            if transcript.panePresentation == .runningOrWaiting,
               let fallback = AgentTranscriptPanePresentation.runningOrWaitingFallback(
                   isWaitingForInput: detail.isRunWaitingForInput,
                   isRunIndicatorVisible: showsRunningIndicator,
                   isInteractionCardVisible: detail.hasVisibleRunInteractionCard
               )
            {
                builtDescriptors.append(.init(id: .runFallback(fallback), blockID: nil, topSpacing: 12, estimatedHeight: 24))
            }

            if showsRunningIndicator {
                builtDescriptors.append(.init(
                    id: .runningIndicator,
                    blockID: nil,
                    topSpacing: 12,
                    estimatedHeight: detail.runningIndicatorReservedHeight
                ))
            }

            builtDescriptors.append(.init(
                id: .delegationApproval,
                blockID: nil,
                topSpacing: hasPendingDelegation ? 12 : 0,
                estimatedHeight: hasPendingDelegation ? 140 : 0
            ))

            if let card = activeInteractionCardDescriptor(runInteraction: runInteraction) {
                builtDescriptors.append(card)
            }

            if let pending = pendingSubmission {
                builtDescriptors.append(.init(
                    id: .pendingSubmission(pending.id),
                    blockID: nil,
                    topSpacing: 12,
                    estimatedHeight: 84
                ))
            }

            let cached = AppKitTranscriptTabPool.CachedDescriptors(key: cacheKey, descriptors: builtDescriptors, entryByID: builtEntries)
            tabPool.storeCachedDescriptors(cached, for: tabID)
            revision = cached.revision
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
            case let .runFallback(text):
                view = AnyView(Text(text).font(fontPresetRaw.swiftUIFont(sizeAtNormal: 14, weight: .medium)).foregroundColor(.secondary))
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

        return BuiltRows(identity: identity, revision: revision, descriptors: descriptors, builder: builder)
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

    private func activeInteractionCardDescriptor(
        runInteraction: AgentRunInteractionUISnapshot
    ) -> AppKitTranscriptRowDescriptor? {
        if let request = runInteraction.pendingCodexHookReview {
            return .init(id: .interactionCard("codexHook:\(request.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 200)
        }
        if let review = runInteraction.pendingApplyEditsReview {
            return .init(id: .interactionCard("applyEdits:\(review.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 220)
        }
        if let mergeReview = runInteraction.pendingWorktreeMergeReview {
            return .init(id: .interactionCard("worktreeMerge:\(mergeReview.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 220)
        }
        if let approval = runInteraction.pendingApproval {
            return .init(id: .interactionCard("approval:\(approval.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 180)
        }
        if let request = runInteraction.pendingPermissionsRequest {
            return .init(id: .interactionCard("permissions:\(request.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 180)
        }
        if let request = runInteraction.pendingMCPElicitationRequest {
            return .init(id: .interactionCard("mcpElicitation:\(request.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 200)
        }
        if let request = runInteraction.pendingUserInputRequest {
            return .init(id: .interactionCard("userInput:\(request.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 220)
        }
        if let pendingAskUser = runInteraction.pendingAskUser {
            return .init(id: .interactionCard("askUser:\(pendingAskUser.interaction.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 240)
        }
        if let conflict = runInteraction.activeWorktreeMergeConflict {
            return .init(id: .interactionCard("mergeConflict:\(conflict.id)"), blockID: nil, topSpacing: 12, estimatedHeight: 180)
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
