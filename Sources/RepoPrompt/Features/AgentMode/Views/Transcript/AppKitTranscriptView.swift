import AppKit
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import SwiftUI

// MARK: - Hosting Cell

private struct TranscriptRowHeightObserverView: View {
    let rowID: AppKitTranscriptRowID?
    let width: CGFloat
    let content: AnyView
    let onHeightChange: (AppKitTranscriptRowID, CGFloat) -> Void

    var body: some View {
        content
            .id(rowID)
            .frame(width: width > 0 ? width : nil, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onChange(of: proxy.size.height) { _, newHeight in
                            guard let rowID, newHeight.isFinite else { return }
                            onHeightChange(rowID, newHeight)
                        }
                }
            )
    }
}

/// Reusable AppKit cell wrapping `NSHostingController<AnyView>` that measures exact wrapped
/// SwiftUI heights synchronously via `sizeThatFits(in:)` (preventing row overlap) while reporting
/// dynamic inner resizes (tool-card expand/collapse, streaming growth) without Auto Layout loops.
@MainActor
final class TranscriptRowCellView: NSView {
    var rowID: AppKitTranscriptRowID?
    var configuredWidth: CGFloat = 0
    var onMeasuredHeightChanged: ((AppKitTranscriptRowID, CGFloat) -> Void)?

    private let hostingController: NSHostingController<AnyView>
    private var rawRootView: AnyView
    private var isConfiguring = false
    private var configurationGeneration: UInt64 = 0
    private var lastReportedHeight: CGFloat = 0

    override var isFlipped: Bool {
        true
    }

    init(rootView: AnyView) {
        rawRootView = rootView
        hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = []
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = true
        wantsLayer = false
        hostingController.view.translatesAutoresizingMaskIntoConstraints = true
        hostingController.view.autoresizingMask = []
        addSubview(hostingController.view)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(rowID: AppKitTranscriptRowID, width: CGFloat, rootView: AnyView) {
        self.rowID = rowID
        configuredWidth = width
        rawRootView = rootView
        applyWrappedRootView(width: width)
    }

    func measuredHeight(forWidth width: CGFloat) -> CGFloat {
        let minHeight = rowID.map(AppKitTranscriptLayoutEngine.minimumHeight(for:))
            ?? AppKitTranscriptLayoutMetrics.minimumRowHeight
        guard width > 0 else { return minHeight }
        if abs(configuredWidth - width) >= AppKitTranscriptLayoutMetrics.widthInvalidationEpsilon {
            configuredWidth = width
            applyWrappedRootView(width: width)
        }
        let fitted = hostingController.sizeThatFits(
            in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        )
        let height = fitted.height.isFinite ? fitted.height : minHeight
        let resolved = max(minHeight, height.rounded(.up))
        lastReportedHeight = resolved
        return resolved
    }

    override func layout() {
        super.layout()
        if hostingController.view.frame != bounds {
            hostingController.view.frame = bounds
        }
    }

    private func applyWrappedRootView(width: CGFloat) {
        isConfiguring = true
        defer { isConfiguring = false }
        configurationGeneration &+= 1
        let generation = configurationGeneration
        let currentID = rowID
        let wrapped = TranscriptRowHeightObserverView(
            rowID: currentID,
            width: width,
            content: rawRootView,
            onHeightChange: { [weak self] reportedID, newHeight in
                guard let self, configurationGeneration == generation, !self.isConfiguring, rowID == reportedID else { return }
                let minHeight = AppKitTranscriptLayoutEngine.minimumHeight(for: reportedID)
                let clamped = max(minHeight, newHeight.rounded(.up))
                guard abs(clamped - lastReportedHeight) > AppKitTranscriptLayoutMetrics.heightChangeEpsilon else { return }
                lastReportedHeight = clamped
                onMeasuredHeightChanged?(reportedID, clamped)
            }
        )
        hostingController.rootView = AnyView(wrapped)
    }
}

// MARK: - Native AppKit Scroll View

/// `NSScrollView` subclass that observes real user wheel events synchronously so upward scrolls
/// detach live-bottom following immediately on the very first wheel tick.
@MainActor
final class TranscriptNSScrollView: NSScrollView {
    private(set) var isProcessingWheel = false
    var onWheelScrollResult: ((_ oldOriginY: CGFloat, _ newOriginY: CGFloat, _ deltaY: CGFloat) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        hasVerticalScroller = true
        hasHorizontalScroller = false
        drawsBackground = false
        borderType = .noBorder
        autohidesScrollers = true
        scrollerStyle = .overlay
        contentView.postsBoundsChangedNotifications = true
        contentView.drawsBackground = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseMoved(with _: NSEvent) {
        // Absorb mouse-move events at the scroll-view boundary. Cell `NSHostingView`s already
        // process hover via their own tracking areas before forwarding up the responder chain;
        // letting `mouseMoved` bubble into outer SwiftUI `NSHostingView`s triggers redundant
        // `HoverEventDispatcher` → `NSViewResponder.platformViewHitTest` traversals back down
        // through `NSSplitView`, `NSScrollView`, and every mounted cell.
    }

    override func scrollWheel(with event: NSEvent) {
        let oldOriginY = contentView.bounds.origin.y
        isProcessingWheel = true
        super.scrollWheel(with: event)
        isProcessingWheel = false
        let newOriginY = contentView.bounds.origin.y
        let deltaY = event.scrollingDeltaY
        let originChanged = abs(newOriginY - oldOriginY) > 0.1
        if originChanged || (abs(deltaY) > abs(event.scrollingDeltaX) && abs(deltaY) > 0.5) {
            onWheelScrollResult?(oldOriginY, newOriginY, deltaY)
        }
    }
}

// MARK: - Virtualized Document View

/// Flipped AppKit document view that mounts only visible + overscan transcript rows, reuses
/// `TranscriptRowCellView` instances, caches exact measured heights per row, and keeps scroll
/// offsets pixel-locked on above-viewport height changes or top history prepends.
@MainActor
final class AppKitTranscriptDocumentView: NSView {
    struct MetricsReport: Equatable {
        let scrollMetrics: AgentTranscriptScrollMetrics
        let isFollowingLiveBottom: Bool
    }

    private struct MountedCell {
        let view: TranscriptRowCellView
        var needsMeasurement: Bool
    }

    override var isFlipped: Bool {
        true
    }

    private(set) var layoutEngine: AppKitTranscriptLayoutEngine
    private(set) var followState: AppKitTranscriptScrollFollowState
    private weak var owningScrollView: TranscriptNSScrollView?

    private var mountedCells: [AppKitTranscriptRowID: MountedCell] = [:]
    private var reusePool: [TranscriptRowCellView] = []
    private let maxReusePoolSize = 24

    private var rowViewBuilder: ((AppKitTranscriptRowID) -> AnyView?)?
    private var pendingDynamicHeights: [AppKitTranscriptRowID: CGFloat] = [:]
    private var dynamicResizeScheduled = false
    private var layoutTransactionDepth = 0
    private var isApplyingProgrammaticScroll = false
    private var programmaticScrollGeneration: UInt64 = 0
    private var lastObservedOriginY: CGFloat = 0
    private var isLiveUserScrolling = false
    private var hasLoadableOlderHistory = false
    private var awaitingHistoryPrepend = false
    private var lastReportedMetrics: MetricsReport?
    private var pendingRestoreOffsetY: CGFloat?
    private var renderRevision: UUID?
    private var continuationScheduled = false
    private var needsInitialMeasurements = false

    /// Resizing a clip view can clamp its origin synchronously without user input.
    func setHostFrame(_ frame: NSRect) {
        guard let scrollView = owningScrollView, scrollView.frame != frame else { return }
        performLayoutTransaction { scrollView.frame = frame }
    }

    var onMetricsChanged: ((MetricsReport) -> Void)?
    var onRequestAutoLoadOlderHistory: (() -> Void)?

    private func performLayoutTransaction(_ body: () -> Void) {
        layoutTransactionDepth += 1
        defer { layoutTransactionDepth -= 1 }
        body()
    }

    func disconnectActiveHostCallbacks() {
        onMetricsChanged = nil
        onRequestAutoLoadOlderHistory = nil
        rowViewBuilder = nil
        lastReportedMetrics = nil
        pendingDynamicHeights.removeAll(keepingCapacity: true)
    }

    init(
        scrollView: TranscriptNSScrollView,
        initialHeightCache: [AppKitTranscriptRowID: CGFloat] = [:],
        initialMeasuredWidth: CGFloat = 0,
        isFollowingLiveBottom: Bool = true
    ) {
        owningScrollView = scrollView
        layoutEngine = AppKitTranscriptLayoutEngine(
            heightCache: initialHeightCache,
            measuredWidth: initialMeasuredWidth
        )
        followState = AppKitTranscriptScrollFollowState()
        if !isFollowingLiveBottom {
            followState.detachFromLiveBottom()
        }
        super.init(frame: .zero)
        wantsLayer = false
        installScrollObservers(on: scrollView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func installScrollObservers(on scrollView: TranscriptNSScrollView) {
        scrollView.onWheelScrollResult = { [weak self] oldY, newY, deltaY in
            self?.handleUserWheelScroll(oldOriginY: oldY, newOriginY: newY, deltaY: deltaY)
        }
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleClipViewBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        nc.addObserver(
            self,
            selector: #selector(handleWillStartLiveScroll(_:)),
            name: NSScrollView.willStartLiveScrollNotification,
            object: scrollView
        )
        nc.addObserver(
            self,
            selector: #selector(handleDidEndLiveScroll(_:)),
            name: NSScrollView.didEndLiveScrollNotification,
            object: scrollView
        )
    }

    // MARK: - Public Updates & Commands

    var restorableOffsetY: CGFloat {
        pendingRestoreOffsetY ?? currentVisibleMinY
    }

    var currentVisibleMinY: CGFloat {
        owningScrollView?.contentView.bounds.origin.y ?? 0
    }

    var currentViewportHeight: CGFloat {
        owningScrollView?.contentView.bounds.height ?? 0
    }

    var currentContentWidth: CGFloat {
        let viewportWidth = owningScrollView?.contentView.bounds.width ?? frame.width
        return max(
            120,
            viewportWidth - AppKitTranscriptLayoutMetrics.leadingInset - AppKitTranscriptLayoutMetrics.trailingGutter
        )
    }

    func mountedCellFrame(for id: AppKitTranscriptRowID) -> NSRect? {
        mountedCells[id]?.view.frame
    }

    func update(
        descriptors: [AppKitTranscriptRowDescriptor],
        bottomClearance: CGFloat,
        hasLoadableOlderHistory: Bool,
        renderRevision: UUID = UUID(),
        rowBuilder: @escaping (AppKitTranscriptRowID) -> AnyView?
    ) {
        let viewportHeight = currentViewportHeight
        let viewportWidth = owningScrollView?.contentView.bounds.width ?? frame.width
        let contentWidth = currentContentWidth
        let widthChanged = layoutEngine.measuredWidth > 0
            && abs(contentWidth - layoutEngine.measuredWidth) >= AppKitTranscriptLayoutMetrics.widthInvalidationEpsilon

        // The descriptor cache changes revision for a new snapshot, even if the IDs
        // and lengths are unchanged. Avoid hashing the streaming text a second time.
        let renderChanged = self.renderRevision != renderRevision
        let descriptorsIdentical = !renderChanged && !widthChanged
            && lastReportedMetrics?.scrollMetrics.viewportHeight == viewportHeight
            && abs(layoutEngine.bottomClearance - bottomClearance) <= 0.5
            && self.hasLoadableOlderHistory == hasLoadableOlderHistory
            && pendingRestoreOffsetY == nil

        self.hasLoadableOlderHistory = hasLoadableOlderHistory
        self.renderRevision = renderRevision
        rowViewBuilder = rowBuilder
        // Do not throw away an evicted tab's measured sizes against a provisional
        // zero-sized clip view. Layout will supply a real width before mounting.
        let measuredContentWidth = viewportWidth > 0 ? contentWidth : 0

        if descriptorsIdentical, !mountedCells.isEmpty || descriptors.isEmpty { return }

        let effectiveVisibleMinY = pendingRestoreOffsetY ?? currentVisibleMinY
        if viewportWidth > 0, viewportHeight > 0, !descriptors.isEmpty {
            pendingRestoreOffsetY = nil
        }

        let anchors = awaitingHistoryPrepend && !followState.isFollowingLiveBottom
            ? layoutEngine.visibleContentAnchors(visibleMinY: effectiveVisibleMinY, viewportHeight: viewportHeight)
            : []
        if !hasLoadableOlderHistory || layoutEngine.descriptors.first?.id != descriptors.first?.id {
            awaitingHistoryPrepend = false
        }
        let targetOriginY = layoutEngine.updateRows(
            descriptors,
            bottomClearance: bottomClearance,
            contentWidth: measuredContentWidth,
            viewportHeight: viewportHeight,
            currentVisibleMinY: effectiveVisibleMinY,
            isFollowingLiveBottom: followState.isFollowingLiveBottom
        )

        // Preserve exact geometry on short transcripts without keeping all those
        // views live. Long transcripts only measure the viewport and overscan.
        needsInitialMeasurements = TranscriptRowStackPolicy.usesExactLayout(rowCount: descriptors.count)
            && descriptors.contains { layoutEngine.cachedHeight(for: $0.id) == nil }

        // Reconfigure only live cells. Off-screen rows receive the current builder
        // on mount, including a row recycled back into the very same hosting view.
        for id in Array(mountedCells.keys) {
            guard layoutEngine.rowIndexByID[id] != nil, var mounted = mountedCells[id] else {
                recycleCell(for: id)
                continue
            }
            guard renderChanged || widthChanged else { continue }
            guard let built = rowBuilder(id) else {
                recycleCell(for: id)
                continue
            }
            pendingDynamicHeights.removeValue(forKey: id)
            mounted.view.configure(rowID: id, width: contentWidth, rootView: built)
            mounted.needsMeasurement = true
            mountedCells[id] = mounted
        }

        performLayoutTransaction {
            syncDocumentFrame(viewportWidth: viewportWidth, viewportHeight: viewportHeight)
            let retained = anchors.first { layoutEngine.rowIndexByID[$0.rowID] != nil }
            let offset = layoutEngine.resolvedVisibleMinY(
                anchor: retained, fallbackVisibleMinY: targetOriginY,
                viewportHeight: viewportHeight, isFollowingLiveBottom: followState.isFollowingLiveBottom
            )
            applyScrollOriginY(offset, animated: false)
            syncVisibleCellsAndMeasure(preserving: retained)
        }
        publishMetricsIfNeeded()
    }

    func handleViewportSizeChanged() {
        guard let scrollView = owningScrollView else { return }
        let viewportWidth = scrollView.contentView.bounds.width
        let viewportHeight = scrollView.contentView.bounds.height
        guard viewportWidth > 0, viewportHeight > 0 else { return }
        let contentWidth = currentContentWidth
        let widthChanged = layoutEngine.measuredWidth > 0
            && abs(contentWidth - layoutEngine.measuredWidth) >= AppKitTranscriptLayoutMetrics.widthInvalidationEpsilon

        let effectiveVisibleMinY = pendingRestoreOffsetY ?? currentVisibleMinY
        let targetOriginY = layoutEngine.updateRows(
            layoutEngine.descriptors,
            bottomClearance: layoutEngine.bottomClearance,
            contentWidth: contentWidth,
            viewportHeight: viewportHeight,
            currentVisibleMinY: effectiveVisibleMinY,
            isFollowingLiveBottom: followState.isFollowingLiveBottom
        )
        if !layoutEngine.descriptors.isEmpty { pendingRestoreOffsetY = nil }
        if widthChanged {
            needsInitialMeasurements = TranscriptRowStackPolicy.usesExactLayout(rowCount: layoutEngine.descriptors.count)
            pendingDynamicHeights.removeAll(keepingCapacity: true)
            for id in mountedCells.keys {
                mountedCells[id]?.needsMeasurement = true
            }
        }
        performLayoutTransaction {
            syncDocumentFrame(viewportWidth: viewportWidth, viewportHeight: viewportHeight)
            applyScrollOriginY(targetOriginY, animated: false)
            syncVisibleCellsAndMeasure()
        }
        publishMetricsIfNeeded()
    }

    func scrollToBottom(animated: Bool) {
        awaitingHistoryPrepend = false
        pendingRestoreOffsetY = nil
        followState.pinToLiveBottom()
        let maxY = layoutEngine.maxScrollY(viewportHeight: currentViewportHeight)
        applyScrollOriginY(maxY, animated: animated)
        syncVisibleCellsAndMeasure()
        let refinedMaxY = layoutEngine.maxScrollY(viewportHeight: currentViewportHeight)
        if abs(refinedMaxY - currentVisibleMinY) > 0.5, followState.isFollowingLiveBottom {
            applyScrollOriginY(refinedMaxY, animated: false)
            syncVisibleCellsAndMeasure()
        }
        publishMetricsIfNeeded()
    }

    func scrollToTop(animated: Bool) {
        awaitingHistoryPrepend = false
        followState.detachFromLiveBottom()
        applyScrollOriginY(0, animated: animated)
        syncVisibleCellsAndMeasure()
        publishMetricsIfNeeded()
    }

    func scrollToBlock(id blockID: String, placement: TranscriptScrollBlockPlacement, animated: Bool) {
        awaitingHistoryPrepend = false
        followState.detachFromLiveBottom()
        guard let targetY = layoutEngine.scrollOffsetForBlock(
            id: blockID,
            placement: placement,
            viewportHeight: currentViewportHeight
        ) else { return }
        if animated {
            applyScrollOriginY(targetY, animated: true) { [weak self] in
                guard let self else { return }
                if let refinedY = layoutEngine.scrollOffsetForBlock(
                    id: blockID,
                    placement: placement,
                    viewportHeight: currentViewportHeight
                ), abs(refinedY - currentVisibleMinY) > 2 {
                    applyScrollOriginY(refinedY, animated: false)
                    syncVisibleCellsAndMeasure()
                    publishMetricsIfNeeded()
                }
            }
        } else {
            applyScrollOriginY(targetY, animated: false)
            syncVisibleCellsAndMeasure()
            if let refinedY = layoutEngine.scrollOffsetForBlock(
                id: blockID,
                placement: placement,
                viewportHeight: currentViewportHeight
            ), abs(refinedY - currentVisibleMinY) > 2 {
                applyScrollOriginY(refinedY, animated: false)
                syncVisibleCellsAndMeasure()
            }
            publishMetricsIfNeeded()
        }
    }

    func prepareHistoryPrepend() {
        awaitingHistoryPrepend = true
        detachFromLiveBottom()
    }

    func detachFromLiveBottom() {
        followState.detachFromLiveBottom()
        publishMetricsIfNeeded()
    }

    func pinToLiveBottom() {
        awaitingHistoryPrepend = false
        followState.pinToLiveBottom()
        publishMetricsIfNeeded()
    }

    func restoreSavedOffset(_ offsetY: CGFloat, isFollowingLiveBottom: Bool) {
        awaitingHistoryPrepend = false
        if isFollowingLiveBottom {
            followState.pinToLiveBottom()
            pendingRestoreOffsetY = nil
        } else {
            followState.detachFromLiveBottom()
            pendingRestoreOffsetY = offsetY
        }
        if currentViewportHeight > 0, !layoutEngine.descriptors.isEmpty {
            let targetY = isFollowingLiveBottom
                ? layoutEngine.maxScrollY(viewportHeight: currentViewportHeight)
                : offsetY
            pendingRestoreOffsetY = nil
            performLayoutTransaction {
                applyScrollOriginY(targetY, animated: false)
                syncVisibleCellsAndMeasure()
            }
            publishMetricsIfNeeded()
        }
    }

    func currentResponseIndex(for responseBlockIDs: [String]) -> Int {
        let distance = layoutEngine.distanceToBottom(visibleMinY: currentVisibleMinY, viewportHeight: currentViewportHeight)
        let isNearBottom = distance <= AppKitTranscriptLayoutMetrics.repinBottomThreshold + 8
        return layoutEngine.currentResponseIndex(
            for: responseBlockIDs,
            visibleMinY: currentVisibleMinY,
            viewportHeight: currentViewportHeight,
            isNearBottom: isNearBottom || followState.isFollowingLiveBottom
        )
    }

    func previousResponseTargetIndex(for responseBlockIDs: [String]) -> Int? {
        let distance = layoutEngine.distanceToBottom(visibleMinY: currentVisibleMinY, viewportHeight: currentViewportHeight)
        let isNearBottom = distance <= AppKitTranscriptLayoutMetrics.repinBottomThreshold + 8
        return layoutEngine.previousResponseTargetIndex(
            for: responseBlockIDs,
            visibleMinY: currentVisibleMinY,
            viewportHeight: currentViewportHeight,
            isNearBottom: isNearBottom || followState.isFollowingLiveBottom
        )
    }

    func nextResponseTargetIndex(for responseBlockIDs: [String]) -> Int? {
        let distance = layoutEngine.distanceToBottom(visibleMinY: currentVisibleMinY, viewportHeight: currentViewportHeight)
        let isNearBottom = distance <= AppKitTranscriptLayoutMetrics.repinBottomThreshold + 8
        return layoutEngine.nextResponseTargetIndex(
            for: responseBlockIDs,
            visibleMinY: currentVisibleMinY,
            viewportHeight: currentViewportHeight,
            isNearBottom: isNearBottom || followState.isFollowingLiveBottom
        )
    }

    func currentMetricsReport() -> MetricsReport {
        let viewportHeight = currentViewportHeight
        let visibleMinY = currentVisibleMinY
        let contentHeight = layoutEngine.totalContentHeight
        let distance = layoutEngine.distanceToBottom(visibleMinY: visibleMinY, viewportHeight: viewportHeight)
        return MetricsReport(
            scrollMetrics: AgentTranscriptScrollMetrics(
                distanceToBottom: distance,
                visibleMinY: visibleMinY,
                contentHeight: contentHeight,
                viewportHeight: viewportHeight
            ),
            isFollowingLiveBottom: followState.isFollowingLiveBottom
        )
    }

    // MARK: - Scroll Event Handling

    private func handleUserWheelScroll(oldOriginY: CGFloat, newOriginY: CGFloat, deltaY: CGFloat) {
        if isApplyingProgrammaticScroll {
            programmaticScrollGeneration &+= 1
            isApplyingProgrammaticScroll = false
            if let scrollView = owningScrollView {
                performLayoutTransaction {
                    scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: newOriginY))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            }
        }
        followState.noteUserScroll(
            oldOriginY: oldOriginY,
            newOriginY: newOriginY,
            wheelDeltaY: deltaY,
            contentHeight: layoutEngine.totalContentHeight,
            viewportHeight: currentViewportHeight
        )
        lastObservedOriginY = newOriginY
        maybeTriggerTopAutoLoad(isScrollingTowardHistory: deltaY > 0 || newOriginY < oldOriginY - 0.5)
        syncVisibleCellsAndMeasure()
        publishMetricsIfNeeded()
    }

    @objc private func handleWillStartLiveScroll(_: Notification) {
        isLiveUserScrolling = true
    }

    @objc private func handleDidEndLiveScroll(_: Notification) {
        isLiveUserScrolling = false
        syncVisibleCellsAndMeasure()
        publishMetricsIfNeeded()
    }

    @objc private func handleClipViewBoundsChanged(_: Notification) {
        guard let scrollView = owningScrollView else { return }
        let newOriginY = scrollView.contentView.bounds.origin.y
        if layoutTransactionDepth == 0, !isApplyingProgrammaticScroll, !scrollView.isProcessingWheel {
            let oldOriginY = lastObservedOriginY
            if isLiveUserScrolling, abs(newOriginY - oldOriginY) > 0.5 {
                followState.noteUserScroll(
                    oldOriginY: oldOriginY,
                    newOriginY: newOriginY,
                    wheelDeltaY: nil,
                    contentHeight: layoutEngine.totalContentHeight,
                    viewportHeight: scrollView.contentView.bounds.height
                )
                maybeTriggerTopAutoLoad(isScrollingTowardHistory: newOriginY < oldOriginY - 0.5 || !followState.isFollowingLiveBottom)
            }
            lastObservedOriginY = newOriginY
            syncVisibleCellsAndMeasure()
            publishMetricsIfNeeded()
        } else {
            lastObservedOriginY = newOriginY
        }
    }

    private func maybeTriggerTopAutoLoad(isScrollingTowardHistory: Bool) {
        guard followState.evaluateTopAutoLoad(
            visibleMinY: currentVisibleMinY,
            contentHeight: layoutEngine.totalContentHeight,
            viewportHeight: currentViewportHeight,
            hasLoadableOlderHistory: hasLoadableOlderHistory,
            isScrollingTowardHistory: isScrollingTowardHistory
        ) else { return }
        onRequestAutoLoadOlderHistory?()
    }

    // MARK: - Virtualization & Synchronous Anchor-Compensated Layout

    private func syncVisibleCellsAndMeasure(preserving anchor: AppKitTranscriptLayoutEngine.Anchor? = nil) {
        guard let scrollView = owningScrollView, rowViewBuilder != nil else { return }
        let viewportWidth = scrollView.contentView.bounds.width
        let viewportHeight = scrollView.contentView.bounds.height
        guard viewportWidth > 0, viewportHeight > 0 else { return }

        let contentWidth = currentContentWidth
        var pass = 0
        while pass < 3 {
            pass += 1
            let initialPass = needsInitialMeasurements
            needsInitialMeasurements = false
            let viewport = layoutEngine.visibleIndexRange(visibleMinY: currentVisibleMinY, viewportHeight: viewportHeight)
            let visibleRange = initialPass ? layoutEngine.descriptors.indices : viewport
            var neededIDs = Set<AppKitTranscriptRowID>()
            neededIDs.reserveCapacity(visibleRange.count)
            for idx in visibleRange {
                neededIDs.insert(layoutEngine.descriptors[idx].id)
            }

            // Keep active interactive forms mounted until resolved so scrolling offscreen
            // doesn't lose unsaved form input.
            for mountedID in Array(mountedCells.keys) where !neededIDs.contains(mountedID) {
                switch mountedID {
                case .interactionCard, .delegationApproval:
                    if layoutEngine.rowIndexByID[mountedID] == nil {
                        recycleCell(for: mountedID)
                    }
                default:
                    recycleCell(for: mountedID)
                }
            }

            var anyHeightChanged = false
            var latestAdjustedY = currentVisibleMinY

            for idx in visibleRange {
                let descriptor = layoutEngine.descriptors[idx]
                if initialPass, !viewport.contains(idx), layoutEngine.cachedHeight(for: descriptor.id) != nil { continue }
                let cellView: TranscriptRowCellView
                var shouldMeasure = false

                if var existing = mountedCells[descriptor.id] {
                    cellView = existing.view
                    if existing.needsMeasurement || layoutEngine.cachedHeight(for: descriptor.id) == nil {
                        shouldMeasure = true
                        existing.needsMeasurement = false
                        mountedCells[descriptor.id] = existing
                    }
                } else {
                    guard let builtView = rowViewBuilder?(descriptor.id) else { continue }
                    cellView = dequeueCell(
                        rowID: descriptor.id,
                        width: contentWidth,
                        rootView: builtView
                    )
                    addSubview(cellView)
                    mountedCells[descriptor.id] = MountedCell(view: cellView, needsMeasurement: false)
                    shouldMeasure = true
                }

                if shouldMeasure {
                    pendingDynamicHeights.removeValue(forKey: descriptor.id)
                    let measured = cellView.measuredHeight(forWidth: contentWidth)
                    let result = layoutEngine.recordMeasuredHeight(
                        measured,
                        for: descriptor.id,
                        viewportHeight: viewportHeight,
                        currentVisibleMinY: latestAdjustedY,
                        isFollowingLiveBottom: followState.isFollowingLiveBottom
                    )
                    if result.didChange {
                        anyHeightChanged = true
                        latestAdjustedY = result.adjustedVisibleMinY
                    }
                }
            }

            performLayoutTransaction {
                syncDocumentFrame(viewportWidth: viewportWidth, viewportHeight: viewportHeight)
                if anyHeightChanged {
                    let offset = layoutEngine.resolvedVisibleMinY(
                        anchor: anchor, fallbackVisibleMinY: latestAdjustedY,
                        viewportHeight: viewportHeight, isFollowingLiveBottom: followState.isFollowingLiveBottom
                    )
                    applyScrollOriginY(offset, animated: false)
                }
                positionMountedCells(contentWidth: contentWidth)
            }
            if !anyHeightChanged, !initialPass { return }
        }

        // A run of overestimated rows can expose additional cells on every pass.
        // Bound synchronous work while continuing until the viewport is covered.
        let remaining = layoutEngine.visibleIndexRange(visibleMinY: currentVisibleMinY, viewportHeight: viewportHeight)
        guard !continuationScheduled, remaining.contains(where: { mountedCells[layoutEngine.descriptors[$0].id] == nil }) else { return }
        continuationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            continuationScheduled = false
            guard rowViewBuilder != nil else { return }
            syncVisibleCellsAndMeasure()
            publishMetricsIfNeeded()
        }
    }

    private func positionMountedCells(contentWidth: CGFloat) {
        let x = AppKitTranscriptLayoutMetrics.leadingInset
        for (id, mounted) in mountedCells {
            guard let index = layoutEngine.rowIndexByID[id],
                  let geometry = layoutEngine.rowFrameY(at: index)
            else { continue }
            let targetFrame = NSRect(x: x, y: geometry.originY, width: contentWidth, height: geometry.height)
            if mounted.view.frame != targetFrame {
                mounted.view.frame = targetFrame
                mounted.view.needsLayout = true
            }
        }
    }

    private func syncDocumentFrame(viewportWidth: CGFloat, viewportHeight: CGFloat) {
        let targetWidth = max(1, viewportWidth)
        let targetHeight = max(viewportHeight, layoutEngine.totalContentHeight)
        if abs(frame.width - targetWidth) > 0.5 || abs(frame.height - targetHeight) > 0.5 {
            frame = NSRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
        }
    }

    private func applyScrollOriginY(
        _ targetY: CGFloat,
        animated: Bool,
        onAnimationComplete: (@MainActor () -> Void)? = nil
    ) {
        guard let scrollView = owningScrollView else { return }
        let maxY = layoutEngine.maxScrollY(viewportHeight: scrollView.contentView.bounds.height)
        let clampedY = max(0, min(maxY, targetY))
        let currentY = scrollView.contentView.bounds.origin.y
        guard abs(clampedY - currentY) > 0.5 else {
            onAnimationComplete?()
            return
        }

        programmaticScrollGeneration &+= 1
        let generation = programmaticScrollGeneration
        isApplyingProgrammaticScroll = true
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: clampedY))
            } completionHandler: { [weak self, weak scrollView] in
                Task { @MainActor in
                    guard let self, let scrollView else { return }
                    guard self.programmaticScrollGeneration == generation else { return }
                    self.isApplyingProgrammaticScroll = false
                    self.lastObservedOriginY = scrollView.contentView.bounds.origin.y
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    self.syncVisibleCellsAndMeasure()
                    self.publishMetricsIfNeeded()
                    onAnimationComplete?()
                }
            }
        } else {
            performLayoutTransaction {
                scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: clampedY))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                lastObservedOriginY = scrollView.contentView.bounds.origin.y
            }
            isApplyingProgrammaticScroll = false
            onAnimationComplete?()
        }
    }

    // MARK: - Cell Reuse & Dynamic Intrinsic Resizing

    private func dequeueCell(
        rowID: AppKitTranscriptRowID,
        width: CGFloat,
        rootView: AnyView
    ) -> TranscriptRowCellView {
        let cell: TranscriptRowCellView
        if let recycled = reusePool.popLast() {
            cell = recycled
            cell.configure(rowID: rowID, width: width, rootView: rootView)
        } else {
            cell = TranscriptRowCellView(rootView: rootView)
            cell.configure(rowID: rowID, width: width, rootView: rootView)
        }
        cell.onMeasuredHeightChanged = { [weak self] changedID, newHeight in
            self?.scheduleDynamicHeightUpdate(for: changedID, height: newHeight)
        }
        return cell
    }

    private func recycleCell(for id: AppKitTranscriptRowID) {
        pendingDynamicHeights.removeValue(forKey: id)
        guard let removed = mountedCells.removeValue(forKey: id) else { return }
        removed.view.onMeasuredHeightChanged = nil
        removed.view.removeFromSuperview()
        if reusePool.count < maxReusePoolSize {
            reusePool.append(removed.view)
        }
    }

    private func scheduleDynamicHeightUpdate(for id: AppKitTranscriptRowID, height: CGFloat) {
        guard rowViewBuilder != nil, let cell = mountedCells[id], !cell.needsMeasurement else { return }
        pendingDynamicHeights[id] = height
        guard !dynamicResizeScheduled else { return }
        dynamicResizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            dynamicResizeScheduled = false
            let updates = pendingDynamicHeights
            pendingDynamicHeights.removeAll(keepingCapacity: true)
            guard !updates.isEmpty else { return }

            let viewportHeight = currentViewportHeight
            let viewportWidth = owningScrollView?.contentView.bounds.width ?? frame.width
            let contentWidth = currentContentWidth
            var anyChanged = false
            var latestAdjustedY = currentVisibleMinY

            for (rowID, newHeight) in updates where mountedCells[rowID] != nil {
                let result = self.layoutEngine.recordMeasuredHeight(
                    newHeight,
                    for: rowID,
                    viewportHeight: viewportHeight,
                    currentVisibleMinY: latestAdjustedY,
                    isFollowingLiveBottom: self.followState.isFollowingLiveBottom
                )
                if result.didChange {
                    anyChanged = true
                    latestAdjustedY = result.adjustedVisibleMinY
                }
            }

            if anyChanged {
                performLayoutTransaction {
                    self.syncDocumentFrame(viewportWidth: viewportWidth, viewportHeight: viewportHeight)
                    self.applyScrollOriginY(latestAdjustedY, animated: false)
                    self.positionMountedCells(contentWidth: contentWidth)
                }
                syncVisibleCellsAndMeasure()
                publishMetricsIfNeeded()
            }
        }
    }

    private func publishMetricsIfNeeded() {
        let report = currentMetricsReport()
        if let last = lastReportedMetrics,
           last.isFollowingLiveBottom == report.isFollowingLiveBottom,
           abs(last.scrollMetrics.distanceToBottom - report.scrollMetrics.distanceToBottom) < 1,
           abs(last.scrollMetrics.visibleMinY - report.scrollMetrics.visibleMinY) < 1,
           abs(last.scrollMetrics.contentHeight - report.scrollMetrics.contentHeight) < 1,
           abs(last.scrollMetrics.viewportHeight - report.scrollMetrics.viewportHeight) < 1
        {
            return
        }
        lastReportedMetrics = report
        onMetricsChanged?(report)
    }
}

// MARK: - Per-Tab Live Instance Pool (O(1) Tab Switching)

/// Retains live `TranscriptNSScrollView` instances for recently visited tabs and persists compact
/// scroll-offset + height caches for additional tabs so switching tabs never reloads or re-measures
/// the transcript from scratch.
@MainActor
final class AppKitTranscriptTabPool: ObservableObject, TranscriptScrollDriver {
    struct PresentationIdentity: Equatable {
        let scope: AgentSessionPresentationScope?
        let sessionID: UUID?

        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.sessionID == rhs.sessionID else { return false }
            if let left = lhs.scope, let right = rhs.scope {
                return left.sharesMaterializedTranscript(with: right)
            }
            return lhs.scope == nil && rhs.scope == nil
        }
    }

    struct SavedTabState {
        let identity: PresentationIdentity?
        var scrollOffsetY: CGFloat
        var isFollowingLiveBottom: Bool
        var heightCache: [AppKitTranscriptRowID: CGFloat]
        var measuredWidth: CGFloat
    }

    struct DescriptorCacheKey: Equatable {
        let tabID: UUID
        let transcript: AgentTranscriptUISnapshot
        let interaction: AgentRunInteractionUISnapshot
        let renderContext: AgentModeChatDetailView.TranscriptRenderContext
        let submission: AgentComposerPendingSubmission?
        let isRoutingFreshTask: Bool
        let identity: PresentationIdentity
        let bulkDisclosureRevision: UInt64
        let fontPresetRaw: Double
        let isDarkScheme: Bool
        let windowFocused: Bool
        let showsHistoryBanner: Bool
        let archivedBlockCount: Int
        let showsHistoryStartDivider: Bool
        let showsRunningIndicator: Bool
        let delegationRequests: Int
        let delegationConfirmations: Int
    }

    struct CachedDescriptors {
        let revision = UUID()
        let key: DescriptorCacheKey
        let descriptors: [AppKitTranscriptRowDescriptor]
        let entryByID: [AppKitTranscriptRowID: AgentTranscriptRenderEntries.Entry]
    }

    @MainActor
    final class TabInstance {
        let tabID: UUID
        let identity: PresentationIdentity?
        let scrollView: TranscriptNSScrollView
        let documentView: AppKitTranscriptDocumentView

        init(tabID: UUID, identity: PresentationIdentity?, saved: SavedTabState?) {
            self.tabID = tabID
            self.identity = identity
            scrollView = TranscriptNSScrollView(frame: .zero)
            documentView = AppKitTranscriptDocumentView(
                scrollView: scrollView,
                initialHeightCache: saved?.heightCache ?? [:],
                initialMeasuredWidth: saved?.measuredWidth ?? 0,
                isFollowingLiveBottom: saved?.isFollowingLiveBottom ?? true
            )
            scrollView.documentView = documentView
            if let saved, !saved.isFollowingLiveBottom {
                documentView.restoreSavedOffset(saved.scrollOffsetY, isFollowingLiveBottom: false)
            }
        }
    }

    private var liveInstances: [UUID: TabInstance] = [:]
    private var placeholder: TabInstance?
    private var liveLRU: [UUID] = []
    private var savedStates: [UUID: SavedTabState] = [:]
    private var savedLRU: [UUID] = []
    private var cachedDescriptorsByTabID: [UUID: CachedDescriptors] = [:]
    private(set) var activeTabID: UUID?

    var showCompressedHistoryByTabID: [UUID: Bool] = [:]
    var isTranscriptWindowExpandedByTabID: [UUID: Bool] = [:]

    var activeInstance: TabInstance? {
        placeholder ?? activeTabID.flatMap { liveInstances[$0] }
    }

    /// A send belongs to the mounted history, not the transient waiting pane.
    /// Keep this bookkeeping non-published so updating a native view never
    /// invalidates the SwiftUI parent while it is being reconciled.
    var lastPresentedPendingSendByTab: [UUID: UUID] = [:]

    func activeHistory(tabID: UUID, identity: PresentationIdentity) -> AppKitTranscriptDocumentView? {
        guard placeholder == nil, let instance = activeInstance, instance.tabID == tabID,
              instance.identity == identity, instance.scrollView.superview != nil else { return nil }
        return instance.documentView
    }

    func revealPendingSend(
        _ reveal: AgentModeChatDetailView.PendingSendReveal,
        identity: PresentationIdentity,
        currentScope: AgentModeChatDetailView.BottomRevealScope,
        activeTabID: UUID?,
        destinationTabID: UUID?
    ) {
        guard let activeTabID, currentScope.mount.hasTranscript,
              let document = activeHistory(tabID: activeTabID, identity: identity),
              document.layoutEngine.rowIndexByID[.pendingSubmission(reveal.submissionID)] != nil,
              reveal.claim(
                  currentScope: currentScope,
                  activeTabID: activeTabID,
                  destinationTabID: destinationTabID,
                  lastPresented: &lastPresentedPendingSendByTab
              ) else { return }
        document.scrollToBottom(animated: false)
    }

    var isFollowingLiveBottom: Bool {
        activeInstance?.documentView.followState.isFollowingLiveBottom ?? true
    }

    var currentMetricsReport: AppKitTranscriptDocumentView.MetricsReport? {
        activeInstance?.documentView.currentMetricsReport()
    }

    func cachedDescriptors(for tabID: UUID, matching key: DescriptorCacheKey) -> CachedDescriptors? {
        guard let cached = cachedDescriptorsByTabID[tabID], cached.key == key else { return nil }
        return cached
    }

    func storeCachedDescriptors(_ cached: CachedDescriptors, for tabID: UUID) {
        if cached.key.transcript.panePresentation == .transcript {
            cachedDescriptorsByTabID[tabID] = cached
        }
    }

    func activateTab(_ tabID: UUID, identity: PresentationIdentity? = nil, presentingHistory: Bool = true) -> TabInstance {
        // An empty waiting pane or pending first send can arrive before the real
        // transcript. Give it a transient document so it cannot clamp a saved offset
        // or recycle the interactive rows of an already materialized conversation.
        if let placeholder {
            if !presentingHistory, placeholder.tabID == tabID, placeholder.identity == identity { return placeholder }
            placeholder.documentView.disconnectActiveHostCallbacks()
            placeholder.scrollView.removeFromSuperview()
            self.placeholder = nil
            activeTabID = nil
        }
        if !presentingHistory {
            if let previous = activeInstance {
                saveState(from: previous)
                previous.documentView.disconnectActiveHostCallbacks()
            }
            let instance = TabInstance(tabID: tabID, identity: identity, saved: nil)
            placeholder = instance
            activeTabID = tabID
            return instance
        }
        // A tab can outlive its session, writer or workspace. Never reattach forms or
        // apply a saved position from a different installation of the tab.
        if let instance = liveInstances[tabID] {
            if instance.identity != identity { resetTab(tabID) }
        } else if let saved = savedStates[tabID], saved.identity != identity {
            resetTab(tabID)
        }
        if let previousID = activeTabID, previousID != tabID, let previous = liveInstances[previousID] {
            saveState(from: previous)
            previous.documentView.disconnectActiveHostCallbacks()
        }
        activeTabID = tabID

        if let existing = liveInstances[tabID] {
            touchLRU(tabID, in: &liveLRU)
            return existing
        }

        let saved = savedStates[tabID]
        let instance = TabInstance(tabID: tabID, identity: identity, saved: saved)
        liveInstances[tabID] = instance
        touchLRU(tabID, in: &liveLRU)
        evictExcessLiveTabs(preserving: tabID)
        return instance
    }

    func savedState(for tabID: UUID) -> SavedTabState? {
        savedStates[tabID]
    }

    func resetTab(_ tabID: UUID) {
        if let existing = liveInstances.removeValue(forKey: tabID) {
            existing.documentView.disconnectActiveHostCallbacks()
            existing.scrollView.removeFromSuperview()
        }
        liveLRU.removeAll { $0 == tabID }
        lastPresentedPendingSendByTab.removeValue(forKey: tabID)
        savedStates.removeValue(forKey: tabID)
        savedLRU.removeAll { $0 == tabID }
        cachedDescriptorsByTabID.removeValue(forKey: tabID)
        showCompressedHistoryByTabID.removeValue(forKey: tabID)
        isTranscriptWindowExpandedByTabID.removeValue(forKey: tabID)
        if activeTabID == tabID { activeTabID = nil }
    }

    /// Hosted SwiftUI rows can capture the detail and its state objects. Release
    /// those views on departure, preserving only bounded value snapshots.
    func releaseLiveViews() {
        placeholder?.documentView.disconnectActiveHostCallbacks()
        placeholder?.scrollView.removeFromSuperview()
        placeholder = nil
        for instance in liveInstances.values {
            saveState(from: instance)
            instance.documentView.disconnectActiveHostCallbacks()
            instance.scrollView.removeFromSuperview()
        }
        liveInstances.removeAll()
        liveLRU.removeAll()
        cachedDescriptorsByTabID.removeAll()
        activeTabID = nil
    }

    func pruneClosedTabs(keeping validTabIDs: Set<UUID>) {
        for id in Array(liveInstances.keys) where !validTabIDs.contains(id) && id != activeTabID {
            if let removed = liveInstances.removeValue(forKey: id) {
                removed.documentView.disconnectActiveHostCallbacks()
                removed.scrollView.removeFromSuperview()
            }
            liveLRU.removeAll { $0 == id }
        }
        for id in Array(savedStates.keys) where !validTabIDs.contains(id) && id != activeTabID {
            savedStates.removeValue(forKey: id)
            savedLRU.removeAll { $0 == id }
        }
        let uiStateTabIDs = Set(showCompressedHistoryByTabID.keys)
            .union(isTranscriptWindowExpandedByTabID.keys)
            .union(cachedDescriptorsByTabID.keys)
            .union(lastPresentedPendingSendByTab.keys)
        for id in uiStateTabIDs where !validTabIDs.contains(id) && id != activeTabID {
            lastPresentedPendingSendByTab.removeValue(forKey: id)
            showCompressedHistoryByTabID.removeValue(forKey: id)
            isTranscriptWindowExpandedByTabID.removeValue(forKey: id)
            cachedDescriptorsByTabID.removeValue(forKey: id)
        }
    }

    // MARK: - TranscriptScrollDriver

    func scrollToBottom(animated: Bool) {
        activeInstance?.documentView.scrollToBottom(animated: animated)
    }

    func scrollToTop(animated: Bool) {
        activeInstance?.documentView.scrollToTop(animated: animated)
    }

    func scrollToBlock(id blockID: String, placement: TranscriptScrollBlockPlacement, animated: Bool) {
        activeInstance?.documentView.scrollToBlock(id: blockID, placement: placement, animated: animated)
    }

    func detachFromLiveBottom() {
        activeInstance?.documentView.detachFromLiveBottom()
    }

    func pinToLiveBottom() {
        activeInstance?.documentView.pinToLiveBottom()
    }

    func currentResponseIndex(for responseBlockIDs: [String]) -> Int {
        activeInstance?.documentView.currentResponseIndex(for: responseBlockIDs) ?? max(0, responseBlockIDs.count - 1)
    }

    func previousResponseTargetIndex(for responseBlockIDs: [String]) -> Int? {
        activeInstance?.documentView.previousResponseTargetIndex(for: responseBlockIDs)
    }

    func nextResponseTargetIndex(for responseBlockIDs: [String]) -> Int? {
        activeInstance?.documentView.nextResponseTargetIndex(for: responseBlockIDs)
    }

    // MARK: - LRU Management

    private func saveState(from instance: TabInstance) {
        let doc = instance.documentView
        savedStates[instance.tabID] = SavedTabState(
            identity: instance.identity,
            scrollOffsetY: doc.restorableOffsetY,
            isFollowingLiveBottom: doc.followState.isFollowingLiveBottom,
            heightCache: doc.layoutEngine.heightCache,
            measuredWidth: doc.layoutEngine.measuredWidth
        )
        touchLRU(instance.tabID, in: &savedLRU)
        while savedLRU.count > AppKitTranscriptLayoutMetrics.maxSavedTabStates {
            let evicted = savedLRU.removeFirst()
            savedStates.removeValue(forKey: evicted)
            if liveInstances[evicted] == nil {
                showCompressedHistoryByTabID.removeValue(forKey: evicted)
                isTranscriptWindowExpandedByTabID.removeValue(forKey: evicted)
            }
        }
    }

    private func evictExcessLiveTabs(preserving currentTabID: UUID) {
        while liveLRU.count > AppKitTranscriptLayoutMetrics.maxLiveTabsInMemory {
            guard let candidateIndex = liveLRU.firstIndex(where: { $0 != currentTabID }) else { break }
            let evictedID = liveLRU.remove(at: candidateIndex)
            cachedDescriptorsByTabID.removeValue(forKey: evictedID)
            if let evicted = liveInstances.removeValue(forKey: evictedID) {
                saveState(from: evicted)
                evicted.documentView.disconnectActiveHostCallbacks()
                evicted.scrollView.removeFromSuperview()
            }
        }
    }

    private func touchLRU(_ id: UUID, in order: inout [UUID]) {
        order.removeAll { $0 == id }
        order.append(id)
    }
}

// MARK: - SwiftUI Bridge (`NSViewRepresentable`)

@MainActor
final class AppKitTranscriptHostView: NSView {
    private weak var hostedScrollView: TranscriptNSScrollView?
    private weak var hostedDocumentView: AppKitTranscriptDocumentView?
    private var lastLayoutSize: NSSize = .zero

    override var isFlipped: Bool {
        true
    }

    /// Attaches the tab's cached `TranscriptNSScrollView` without triggering a redundant layout
    /// pass (caller performs the single authoritative `doc.update(...)` immediately after).
    func attachScrollView(for instance: AppKitTranscriptTabPool.TabInstance) {
        let scrollView = instance.scrollView
        if hostedScrollView !== scrollView || scrollView.superview !== self {
            if hostedScrollView?.superview === self { hostedScrollView?.removeFromSuperview() }
            instance.documentView.setHostFrame(bounds)
            scrollView.autoresizingMask = []
            addSubview(scrollView)
            hostedScrollView = scrollView
            hostedDocumentView = instance.documentView
            lastLayoutSize = bounds.size
        } else {
            instance.documentView.setHostFrame(bounds)
        }
    }

    func disconnectHostedDocument() {
        if hostedScrollView?.superview === self {
            hostedDocumentView?.disconnectActiveHostCallbacks()
            hostedScrollView?.removeFromSuperview()
        }
        hostedScrollView = nil
        hostedDocumentView = nil
    }

    override func layout() {
        super.layout()
        guard hostedScrollView?.superview === self else { return }
        hostedDocumentView?.setHostFrame(bounds)
        if bounds.size != lastLayoutSize {
            lastLayoutSize = bounds.size
            hostedDocumentView?.handleViewportSizeChanged()
        }
    }
}

struct AppKitTranscriptView: NSViewRepresentable {
    let tabID: UUID
    let tabPool: AppKitTranscriptTabPool
    let identity: AppKitTranscriptTabPool.PresentationIdentity
    let presentingHistory: Bool
    let renderRevision: UUID
    let descriptors: [AppKitTranscriptRowDescriptor]
    let bottomClearance: CGFloat
    let hasLoadableOlderHistory: Bool
    let rowBuilder: (AppKitTranscriptRowID) -> AnyView?
    let onDocumentUpdated: () -> Void
    let onMetricsChanged: (AppKitTranscriptDocumentView.MetricsReport) -> Void
    let onRequestAutoLoadOlderHistory: () -> Void

    func makeNSView(context _: Context) -> AppKitTranscriptHostView {
        let view = AppKitTranscriptHostView(frame: .zero)
        view.setAccessibilityIdentifier("agentTranscript.scrollView")
        return view
    }

    func updateNSView(_ nsView: AppKitTranscriptHostView, context _: Context) {
        let instance = tabPool.activateTab(tabID, identity: identity, presentingHistory: presentingHistory)
        let doc = instance.documentView
        doc.onMetricsChanged = { [weak tabPool, weak instance, onMetricsChanged] report in
            guard let instance, tabPool?.activeInstance === instance else { return }
            onMetricsChanged(report)
        }
        doc.onRequestAutoLoadOlderHistory = { [weak tabPool, weak instance, onRequestAutoLoadOlderHistory] in
            guard let instance, tabPool?.activeInstance === instance else { return }
            onRequestAutoLoadOlderHistory()
        }
        nsView.attachScrollView(for: instance)
        doc.update(
            descriptors: descriptors,
            bottomClearance: bottomClearance,
            hasLoadableOlderHistory: hasLoadableOlderHistory,
            renderRevision: renderRevision,
            rowBuilder: rowBuilder
        )
        onDocumentUpdated()
    }

    static func dismantleNSView(_ nsView: AppKitTranscriptHostView, coordinator _: ()) {
        nsView.disconnectHostedDocument()
    }
}
