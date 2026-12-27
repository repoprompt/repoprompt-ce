import AppKit
import Combine
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import RepoPromptInstrumentation
import SwiftUI

/// Pure navigation and anchor-preserving history-prepend helpers shared by
/// `AgentModeChatDetailView` without inflating the main view extension files.
enum AgentTranscriptHistoryNavigationPolicy {
    static func resolvedNavigationResponseIndex(
        navigation: AgentTranscriptRenderEntries.Navigation,
        state: HistoryPrependAnchorState,
        currentTabID: UUID?,
        isNearBottom: Bool,
        isPinnedToLiveBottom: Bool,
        visibleMinY: CGFloat
    ) -> Int {
        guard !navigation.responseIDs.isEmpty else { return 0 }
        if state.navigationTabID == currentTabID,
           let selected = state.navigationResponseID,
           let index = navigation.indexByResponseID[selected]
        {
            return index
        }
        let last = navigation.responseIDs.count - 1
        return isNearBottom || isPinnedToLiveBottom || visibleMinY > 120 ? last : 0
    }

    static func makePendingPrependAnchor(
        tabID: UUID?,
        blocks: [AgentTranscriptRenderBlock],
        metrics: AgentTranscriptScrollMetrics,
        revealsArchivedHistory: Bool
    ) -> PendingHistoryPrependAnchor? {
        guard let index = blocks.firstIndex(where: { $0.kind != .collapsedHistoryRange }), let last = blocks.last else {
            return nil
        }
        return PendingHistoryPrependAnchor(
            tabID: tabID,
            anchorBlockID: blocks[index].id,
            previousMetrics: metrics,
            previousSuffixCount: blocks.count - index,
            previousTail: last,
            revealsArchivedHistory: revealsArchivedHistory
        )
    }

    static func evaluateTopAutoLoad(
        state: inout HistoryPrependAnchorState,
        metrics: AgentTranscriptScrollMetrics,
        isTranscriptVisible: Bool,
        hasLoadableOlderHistory: Bool,
        isScrollingTowardHistory: Bool
    ) -> Bool {
        guard isTranscriptVisible,
              metrics.viewportHeight > 0,
              metrics.contentHeight > metrics.viewportHeight + 40
        else {
            return false
        }
        if metrics.visibleMinY > 220 {
            state.isArmedForTopAutoLoad = true
            return false
        }
        guard metrics.visibleMinY <= 120,
              state.isArmedForTopAutoLoad,
              state.pendingAnchor == nil,
              hasLoadableOlderHistory,
              isScrollingTowardHistory
        else {
            return false
        }
        return true
    }

    enum PrependCorrection: Equatable {
        case offset(CGFloat)
        case anchor(String)
    }

    static func settlePendingPrepend(
        state: inout HistoryPrependAnchorState,
        currentTabID: UUID?,
        metrics: AgentTranscriptScrollMetrics,
        presentation: AgentTranscriptPresentationSnapshot,
        supportsOffsets: Bool
    ) -> PrependCorrection? {
        guard let pending = state.pendingAnchor else { return nil }
        guard pending.tabID == currentTabID, presentation.tabID == currentTabID else {
            state.pendingAnchor = nil
            return nil
        }
        // A streaming reply can grow before the requested history is available.
        // Only the matching window or archive transition authorizes a correction.
        let loaded = pending.revealsArchivedHistory ? presentation.isCompressedHistoryRevealed : presentation.isTranscriptWindowExpanded
        guard loaded else { return nil }
        let blocks = presentation.visibleBlocks
        guard let anchor = blocks.firstIndex(where: { $0.id == pending.anchorBlockID }),
              blocks[..<anchor].contains(where: { $0.kind != .collapsedHistoryRange })
        else {
            state.pendingAnchor = nil
            return nil
        }
        // macOS 14 has no scroll geometry callback. Also use the stable row if a
        // simultaneous tail update or resize makes total height an unsafe estimate.
        let previous = pending.previousMetrics
        guard supportsOffsets, previous.viewportHeight > 0, previous.viewportHeight == metrics.viewportHeight,
              blocks.count - anchor == pending.previousSuffixCount, blocks.last == pending.previousTail
        else {
            state.pendingAnchor = nil
            return .anchor(pending.anchorBlockID)
        }
        let delta = metrics.contentHeight - previous.contentHeight
        guard delta != 0 else { return nil }
        state.pendingAnchor = nil
        guard delta > 0 else { return .anchor(pending.anchorBlockID) }
        return .offset(max(0, previous.visibleMinY + delta))
    }

    static func syncBlockExpansion(
        blocks: [AgentTranscriptRenderBlock],
        expansion: inout [String: Bool],
        defaults: inout [String: Bool]
    ) {
        // Retain already-presented expansion states and explicit choices rather than
        // auto-folding open blocks when defaultPresentation transitions to `.collapsed`.
        guard !expansion.isEmpty || !defaults.isEmpty else { return }
        let validIDs = Set(blocks.map(\.id))
        var nextExpansion = expansion.filter { validIDs.contains($0.key) }
        var nextDefaults = defaults.filter { validIDs.contains($0.key) }
        for block in blocks {
            guard nextExpansion[block.id] != nil || nextDefaults[block.id] != nil else { continue }
            guard block.supportsActivityExpansion else {
                nextExpansion.removeValue(forKey: block.id)
                nextDefaults.removeValue(forKey: block.id)
                continue
            }
            nextDefaults[block.id] = block.defaultPresentation == .expanded
        }
        if nextExpansion != expansion { expansion = nextExpansion }
        if nextDefaults != defaults { defaults = nextDefaults }
    }
}

struct AgentTranscriptClusterToolChipsView: View {
    let groups: [ClusterToolGroup]
    let fontPreset: FontScalePreset

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                if index > 0 {
                    Text("·")
                        .font(.system(size: 9))
                        .foregroundStyle(.quaternary)
                        .padding(.horizontal, 4)
                }
                HStack(spacing: 3) {
                    Image(systemName: group.icon)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                    Text(group.label)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct AgentTranscriptCollapsedSummaryCard<Content: View>: View {
    let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            content
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(
            maxWidth: .infinity,
            minHeight: AgentTranscriptCollapsedCardMetrics.collapsedHeight,
            maxHeight: AgentTranscriptCollapsedCardMetrics.collapsedHeight,
            alignment: .leading
        )
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(BubbleColors.toolResultBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
        )
    }
}

struct AgentTranscriptRunningIndicatorView: View {
    let statusText: String
    let runStartedAt: Date?
    let isWindowFocused: Bool
    let fontPreset: FontScalePreset

    var body: some View {
        HStack(spacing: 6) {
            AgentRowActivityArc()
            Text(statusText)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let runStartedAt {
                AgentRunningElapsedText(startedAt: runStartedAt, isLive: isWindowFocused)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private extension View {
    func transcriptHistoryActionSurface(verticalPadding: CGFloat) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, verticalPadding)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.96))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
            )
    }
}

struct AgentTranscriptHistoryTopBanner: View {
    let fontPreset: FontScalePreset
    let onLoadOlder: () -> Void

    var body: some View {
        Button(action: onLoadOlder) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("Load earlier messages")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text("Show older")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .transcriptHistoryActionSurface(verticalPadding: 8)
        }
        .buttonStyle(.plain)
    }
}

struct AgentTranscriptRetainedHistoryStartDivider: View {
    let fontPreset: FontScalePreset

    var body: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(Color.secondary.opacity(0.18))
                .frame(height: 0.5)
            Text("Start of retained history")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10.5, weight: .medium))
                .foregroundStyle(.tertiary)
                .fixedSize()
            Rectangle()
                .fill(Color.secondary.opacity(0.18))
                .frame(height: 0.5)
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("agentTranscript.startOfRetainedHistory")
    }
}

struct AgentTranscriptCollapsedHistoryRangeButton: View {
    let hiddenTurnCount: Int
    let fontPreset: FontScalePreset
    let onLoadOlder: () -> Void

    var body: some View {
        let turnLabel = hiddenTurnCount == 1 ? "earlier turn" : "earlier turns"
        Button(action: onLoadOlder) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.up.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Earlier transcript turns available")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("Load \(hiddenTurnCount) \(turnLabel).")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text("Load older")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .transcriptHistoryActionSurface(verticalPadding: 9)
        }
        .buttonStyle(.plain)
    }
}

/// On macOS 14 there are no SwiftUI scroll phases. Observe only the enclosing
/// transcript so that scrolling a nested tool card cannot reset response navigation.
struct LegacyTranscriptScrollObserver: NSViewRepresentable {
    let userMoved: () -> Void

    final class Probe: NSView {
        var userMoved: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let name = NSScrollView.willStartLiveScrollNotification
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
            guard window != nil, let scrollView = enclosingScrollView else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(scrollBegan(_:)), name: name, object: scrollView)
        }

        @objc private func scrollBegan(_: Notification) {
            userMoved?()
        }
    }

    func makeNSView(context: Context) -> Probe {
        Probe(frame: .zero)
    }

    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.userMoved = userMoved
    }

    static func dismantleNSView(_ nsView: Probe, coordinator: ()) {
        nsView.userMoved = nil
    }
}

/// Owns macOS 15 `ScrollPosition` for anchor-preserving top-history prepend without
/// introducing any reactive state on `AgentModeChatDetailView` or `AgentTranscriptScrollEngine`.
@available(macOS 15.0, *)
struct ModernTranscriptScrollContainer<Content: View>: View {
    let holdBottom: Bool
    let didChatChange: Bool
    let offsetCommands: PassthroughSubject<CGFloat, Never>
    let metricsFromGeometry: (ScrollGeometry) -> AgentTranscriptScrollMetrics
    let onMetricsChanged: (AgentTranscriptScrollMetrics) -> Void
    let onPhaseChanged: (ScrollPhase, ScrollPhase, AgentTranscriptScrollMetrics) -> Void
    @ViewBuilder let content: () -> Content

    @State private var scrollPosition = ScrollPosition()

    var body: some View {
        ScrollView {
            content()
        }
        .scrollPosition($scrollPosition)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(holdBottom ? .bottom : nil, for: .sizeChanges)
        .coordinateSpace(name: TranscriptBottomRevealFrameKey.coordinateSpace)
        .accessibilityIdentifier("agentTranscript.scrollView")
        .transaction { txn in
            if didChatChange { txn.disablesAnimations = true }
        }
        .onReceive(offsetCommands) { targetY in
            var txn = Transaction(animation: nil)
            txn.disablesAnimations = true
            withTransaction(txn) {
                scrollPosition.scrollTo(y: max(0, targetY))
            }
        }
        .onScrollGeometryChange(for: AgentTranscriptScrollMetrics.self, of: { geometry in
            metricsFromGeometry(geometry)
        }, action: { _, newMetrics in
            onMetricsChanged(newMetrics)
        })
        .onScrollPhaseChange { oldPhase, newPhase, context in
            onPhaseChanged(oldPhase, newPhase, metricsFromGeometry(context.geometry))
        }
    }
}

/// Observes only `AgentTranscriptScrollOverlayButtonStore` so toggling the floating
/// navigation controls during scrolling never re-evaluates the transcript `ScrollView`
/// or `LazyVStack`.
@MainActor
struct AgentTranscriptScrollOverlayButtons: View {
    let store: AgentTranscriptScrollOverlayButtonStore
    let composerBottomInset: CGFloat
    let onForceDetach: () -> Void
    let onScrollToTop: () -> Void
    let onPreviousResponse: () -> Void
    let onNextResponse: () -> Void
    let onToggleFoldAllTools: () -> Void
    let onScrollToBottom: () -> Void

    private var showsNavigationRail: Bool {
        store.showScrollToTop
            || store.showResponseHopControls
            || store.hasExpandableToolContent
            || store.showScrollToBottom
    }

    var body: some View {
        VStack(spacing: 8) {
            #if DEBUG
                if store.showStressForceDetach {
                    Button(action: onForceDetach) {
                        Image(systemName: "arrow.up.left.circle.fill")
                            .resizable()
                            .frame(width: 30, height: 30)
                            .foregroundColor(.accentColor)
                    }
                    .buttonStyle(SmallRoundButtonStyle())
                    .hoverTooltip("Force detach for stress validation")
                    .accessibilityIdentifier("agentStress.forceDetach")
                }
            #endif

            if showsNavigationRail {
                VStack(spacing: 2) {
                    if store.showScrollToTop {
                        navRailButton(
                            systemImage: "arrow.up.to.line",
                            tooltip: "Scroll to top",
                            identifier: "agentTranscript.scrollToTop",
                            action: onScrollToTop
                        )
                    }

                    if store.showResponseHopControls {
                        if store.showScrollToTop {
                            navRailDivider
                        }
                        navRailButton(
                            systemImage: "chevron.up",
                            tooltip: "Previous agent response",
                            identifier: "agentTranscript.previousResponse",
                            isDisabled: !store.canHopToPreviousResponse,
                            action: onPreviousResponse
                        )
                        navRailButton(
                            systemImage: "chevron.down",
                            tooltip: "Next agent response",
                            identifier: "agentTranscript.nextResponse",
                            isDisabled: !store.canHopToNextResponse,
                            action: onNextResponse
                        )
                    }

                    if store.hasExpandableToolContent {
                        if store.showScrollToTop || store.showResponseHopControls {
                            navRailDivider
                        }
                        navRailButton(
                            systemImage: store.areToolsBulkFolded
                                ? "rectangle.expand.vertical"
                                : "rectangle.compress.vertical",
                            tooltip: store.areToolsBulkFolded
                                ? "Expand all tool calls"
                                : "Fold all tool calls",
                            identifier: "agentTranscript.toggleFoldAllTools",
                            action: onToggleFoldAllTools
                        )
                    }

                    if store.showScrollToBottom {
                        if store.showScrollToTop || store.showResponseHopControls || store.hasExpandableToolContent {
                            navRailDivider
                        }
                        navRailButton(
                            systemImage: "arrow.down.to.line",
                            tooltip: "Scroll to bottom",
                            identifier: "agentTranscript.scrollToBottom",
                            isProminent: true,
                            action: onScrollToBottom
                        )
                    }
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 4)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.12), radius: 6, y: 2)
                .accessibilityIdentifier("agentTranscript.navigationRail")
            }
        }
        .padding(.trailing, 24)
        .padding(.bottom, 24 + composerBottomInset)
    }

    private var navRailDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.1))
            .frame(width: 14, height: 0.5)
            .padding(.vertical, 2)
    }

    private func navRailButton(
        systemImage: String,
        tooltip: String,
        identifier: String,
        isDisabled: Bool = false,
        isProminent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: isProminent ? .bold : .semibold))
                .foregroundColor(
                    isDisabled
                        ? .secondary.opacity(0.35)
                        : (isProminent ? .accentColor : .primary.opacity(0.8))
                )
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .hoverTooltip(tooltip)
        .accessibilityIdentifier(identifier)
    }
}

struct AgentRunningElapsedText: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    let startedAt: Date
    let isLive: Bool
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    var body: some View {
        if isLive {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
                #if DEBUG
                    let _ = perfRecorder.increment("timeline.runningIndicator.tick")
                #endif
                elapsedText(now: timeline.date)
            }
        } else {
            elapsedText(now: Date())
        }
    }

    private func elapsedText(now: Date) -> some View {
        let elapsedSeconds = max(0, Int(now.timeIntervalSince(startedAt)))
        return Text("· \(AgentRuntimeDurationFormatter.string(totalSeconds: elapsedSeconds))")
            .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
            .foregroundColor(.secondary.opacity(0.75))
            .monospacedDigit()
    }
}
