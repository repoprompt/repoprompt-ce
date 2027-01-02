import AppKit
import RepoPromptInstrumentation
import SwiftUI

// MARK: - Virtualized Row Descriptor

/// Lightweight row descriptor passed into `AppKitVirtualizedListView`.
/// `renderKey` controls cell invalidation: mounted visible rows skip SwiftUI body evaluation
/// completely whenever `renderKey` is unchanged.
package struct AppKitVirtualizedListRow<ID: Hashable, RenderKey: Equatable> {
    package let id: ID
    package let renderKey: RenderKey
    package let estimatedHeight: CGFloat

    package init(id: ID, renderKey: RenderKey, estimatedHeight: CGFloat = 64) {
        self.id = id
        self.renderKey = renderKey
        self.estimatedHeight = estimatedHeight
    }
}

// MARK: - Optional Dynamic Height Observer Wrapper

private struct AppKitVirtualizedHeightObserverView<ID: Hashable>: View {
    let rowID: ID
    let width: CGFloat
    let content: AnyView
    let onHeightChange: (ID, CGFloat) -> Void

    var body: some View {
        content
            .frame(width: width > 0 ? width : nil, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onChange(of: proxy.size.height) { _, newHeight in
                            guard newHeight.isFinite, newHeight > 0 else { return }
                            onHeightChange(rowID, newHeight)
                        }
                }
            )
    }
}

// MARK: - Recycled Hosting Cell

@MainActor
private final class AppKitVirtualizedListCellView<ID: Hashable, RenderKey: Equatable>: NSView {
    var rowID: ID?
    var lastRenderKey: RenderKey?
    var configuredWidth: CGFloat = 0
    var onMeasuredHeightChanged: ((ID, CGFloat) -> Void)?

    private let hostingController: NSHostingController<AnyView>
    private var isConfiguring = false
    private var configurationGeneration: UInt64 = 0
    private var lastReportedHeight: CGFloat = 0

    override var isFlipped: Bool {
        true
    }

    init() {
        hostingController = NSHostingController(rootView: AnyView(EmptyView()))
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

    @discardableResult
    func configure(
        rowID: ID,
        width: CGFloat,
        renderKey: RenderKey,
        observesDynamicHeight: Bool,
        view: () -> AnyView
    ) -> Bool {
        let widthChanged = abs(configuredWidth - width) >= 0.5
        let needsUpdate = self.rowID != rowID || lastRenderKey != renderKey || (observesDynamicHeight && widthChanged)
        self.rowID = rowID
        if needsUpdate {
            isConfiguring = true
            defer { isConfiguring = false }
            lastRenderKey = renderKey
            configuredWidth = width
            configurationGeneration &+= 1
            let generation = configurationGeneration
            let rawContent = view()
            if observesDynamicHeight {
                hostingController.rootView = AnyView(
                    AppKitVirtualizedHeightObserverView(
                        rowID: rowID,
                        width: width,
                        content: rawContent,
                        onHeightChange: { [weak self] reportedID, newHeight in
                            guard let self,
                                  !isConfiguring,
                                  configurationGeneration == generation,
                                  self.rowID == reportedID
                            else { return }
                            let clamped = max(16, newHeight.rounded(.up))
                            guard abs(clamped - lastReportedHeight) >= 1.0 else { return }
                            lastReportedHeight = clamped
                            onMeasuredHeightChanged?(reportedID, clamped)
                        }
                    )
                )
            } else {
                hostingController.rootView = rawContent
            }
            return true
        }
        if widthChanged {
            configuredWidth = width
            return true
        }
        return false
    }

    func measuredHeight(forWidth width: CGFloat, fallback: CGFloat) -> CGFloat {
        guard width > 0 else { return fallback }
        let fitted = hostingController.sizeThatFits(
            in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        )
        let resolved: CGFloat = if fitted.height.isFinite, fitted.height > 0 {
            max(16, fitted.height.rounded(.up))
        } else {
            fallback
        }
        lastReportedHeight = resolved
        return resolved
    }

    func resetForReuse() {
        isConfiguring = true
        defer { isConfiguring = false }
        rowID = nil
        lastRenderKey = nil
        configuredWidth = 0
        lastReportedHeight = 0
        configurationGeneration &+= 1
        onMeasuredHeightChanged = nil
        hostingController.rootView = AnyView(EmptyView())
    }

    override func layout() {
        super.layout()
        if hostingController.view.frame != bounds {
            hostingController.view.frame = bounds
        }
    }
}

// MARK: - Virtualized Document View

@MainActor
package final class AppKitVirtualizedListDocumentView<ID: Hashable, RenderKey: Equatable>: NSView {
    private static var viewportOverscan: CGFloat {
        180
    }

    private static var maxPooledCells: Int {
        24
    }

    private var rows: [AppKitVirtualizedListRow<ID, RenderKey>] = []
    private var rowFrames: [(y: CGFloat, height: CGFloat)] = []
    private var measuredHeightsByRowID: [ID: CGFloat] = [:]
    private var measuredWidth: CGFloat = 0
    private var contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    private var rowSpacing: CGFloat = 8
    private var bottomPadding: CGFloat = 0
    private var observesDynamicHeight = false
    private var currentResetToken: AnyHashable?

    private var mountedCellsByRowID: [ID: AppKitVirtualizedListCellView<ID, RenderKey>] = [:]
    private var cellPool: [AppKitVirtualizedListCellView<ID, RenderKey>] = []
    private var isReconciling = false
    private(set) var needsReconcileAfterLayout = false
    private var lastReportedGeometry: (contentHeight: CGFloat, visibleMaxY: CGFloat)?

    var buildView: ((ID, RenderKey) -> AnyView)?
    var onScrollGeometryChanged: ((CGFloat, CGFloat) -> Void)?

    package var mountedRowCount: Int {
        mountedCellsByRowID.count
    }

    package var totalRowCount: Int {
        rows.count
    }

    override package var isFlipped: Bool {
        true
    }

    func update(
        resetToken: AnyHashable?,
        rows: [AppKitVirtualizedListRow<ID, RenderKey>],
        contentInsets: NSEdgeInsets,
        rowSpacing: CGFloat,
        bottomPadding: CGFloat,
        observesDynamicHeight: Bool,
        visibleRect: CGRect,
        viewportWidth: CGFloat
    ) -> Bool {
        let didReset = currentResetToken != resetToken
        if didReset {
            currentResetToken = resetToken
            measuredHeightsByRowID.removeAll(keepingCapacity: true)
            lastReportedGeometry = nil
            unmountAllCells()
        }
        self.rows = rows
        self.contentInsets = contentInsets
        self.rowSpacing = rowSpacing
        self.bottomPadding = bottomPadding
        self.observesDynamicHeight = observesDynamicHeight

        let contentWidth = max(0, viewportWidth - contentInsets.left - contentInsets.right)
        if contentWidth > 0, abs(measuredWidth - contentWidth) >= 0.5 {
            measuredWidth = contentWidth
            measuredHeightsByRowID.removeAll(keepingCapacity: true)
        }

        guard viewportWidth > 0, visibleRect.height > 0 else {
            needsReconcileAfterLayout = true
            return didReset
        }

        needsReconcileAfterLayout = false
        rebuildLayoutFrames(viewportWidth: viewportWidth)
        reconcileVisibleCells(in: visibleRect, viewportWidth: viewportWidth)
        reportGeometryIfChanged(visibleRect: visibleRect)
        return didReset
    }

    func reconcileForViewportChange(visibleRect: CGRect, viewportWidth: CGFloat) {
        guard viewportWidth > 0, visibleRect.height > 0 else {
            needsReconcileAfterLayout = true
            return
        }
        let contentWidth = max(0, viewportWidth - contentInsets.left - contentInsets.right)
        let widthChanged = contentWidth > 0 && abs(measuredWidth - contentWidth) >= 0.5
        if widthChanged {
            measuredWidth = contentWidth
            measuredHeightsByRowID.removeAll(keepingCapacity: true)
        }
        if needsReconcileAfterLayout || widthChanged {
            needsReconcileAfterLayout = false
            rebuildLayoutFrames(viewportWidth: viewportWidth)
        }
        reconcileVisibleCells(in: visibleRect, viewportWidth: viewportWidth)
        reportGeometryIfChanged(visibleRect: visibleRect)
    }

    func unmountAllCells() {
        for cell in mountedCellsByRowID.values {
            cell.removeFromSuperview()
            recycle(cell)
        }
        mountedCellsByRowID.removeAll(keepingCapacity: true)
    }

    private func handleDynamicHeightChange(rowID: ID, newHeight: CGFloat) {
        guard !isReconciling else { return }
        if let previous = measuredHeightsByRowID[rowID], abs(previous - newHeight) < 1.0 {
            return
        }
        measuredHeightsByRowID[rowID] = newHeight
        guard let scrollView = enclosingScrollView else { return }
        let viewportWidth = scrollView.contentView.bounds.width > 0
            ? scrollView.contentView.bounds.width
            : scrollView.bounds.width
        guard viewportWidth > 0, scrollView.contentView.bounds.height > 0 else { return }
        rebuildLayoutFrames(viewportWidth: viewportWidth)
        reconcileVisibleCells(in: scrollView.contentView.bounds, viewportWidth: viewportWidth)
        reportGeometryIfChanged(visibleRect: scrollView.contentView.bounds)
    }

    private func rebuildLayoutFrames(viewportWidth: CGFloat) {
        rowFrames.removeAll(keepingCapacity: true)
        rowFrames.reserveCapacity(rows.count)
        var y = contentInsets.top
        for (index, row) in rows.enumerated() {
            let height = measuredHeightsByRowID[row.id] ?? row.estimatedHeight
            rowFrames.append((y: y, height: height))
            y += height
            if index + 1 < rows.count {
                y += rowSpacing
            }
        }
        y += contentInsets.bottom + bottomPadding
        let targetHeight = max(y, enclosingScrollView?.contentView.bounds.height ?? 0)
        let targetWidth = max(viewportWidth, 0)
        if abs(frame.width - targetWidth) >= 0.5 || abs(frame.height - targetHeight) >= 0.5 {
            setFrameSize(NSSize(width: targetWidth, height: targetHeight))
        }
    }

    private func visibleIndexRange(in visibleRect: CGRect) -> Range<Int> {
        guard !rowFrames.isEmpty else { return 0 ..< 0 }
        let minY = max(0, visibleRect.minY - Self.viewportOverscan)
        let maxY = visibleRect.maxY + Self.viewportOverscan

        var low = 0
        var high = rowFrames.count
        while low < high {
            let mid = (low + high) >> 1
            let entry = rowFrames[mid]
            if entry.y + entry.height < minY {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let first = low
        guard first < rowFrames.count else { return rowFrames.count ..< rowFrames.count }

        low = first
        high = rowFrames.count
        while low < high {
            let mid = (low + high) >> 1
            if rowFrames[mid].y <= maxY {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return first ..< low
    }

    private func reconcileVisibleCells(in visibleRect: CGRect, viewportWidth: CGFloat) {
        guard !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }

        guard let buildView else { return }
        let contentWidth = max(1, viewportWidth - contentInsets.left - contentInsets.right)

        for pass in 0 ..< 2 {
            let range = visibleIndexRange(in: visibleRect)

            var desiredIDs = Set<ID>()
            desiredIDs.reserveCapacity(range.count)
            for index in range {
                desiredIDs.insert(rows[index].id)
            }

            if !mountedCellsByRowID.isEmpty {
                var toRemove: [ID] = []
                for id in mountedCellsByRowID.keys where !desiredIDs.contains(id) {
                    toRemove.append(id)
                }
                for id in toRemove {
                    if let cell = mountedCellsByRowID.removeValue(forKey: id) {
                        cell.removeFromSuperview()
                        recycle(cell)
                    }
                }
            }

            var heightChanged = false
            var cellsNeedingLayout = Set<ID>()

            for index in range {
                let row = rows[index]
                let rowID = row.id
                let wasMounted = mountedCellsByRowID[rowID] != nil
                let cell: AppKitVirtualizedListCellView<ID, RenderKey>
                if let existing = mountedCellsByRowID[rowID] {
                    cell = existing
                } else {
                    cell = dequeueCell()
                    mountedCellsByRowID[rowID] = cell
                    addSubview(cell)
                }

                if observesDynamicHeight {
                    cell.onMeasuredHeightChanged = { [weak self] changedID, newHeight in
                        self?.handleDynamicHeightChange(rowID: changedID, newHeight: newHeight)
                    }
                } else {
                    cell.onMeasuredHeightChanged = nil
                }

                let contentChanged = cell.configure(
                    rowID: rowID,
                    width: contentWidth,
                    renderKey: row.renderKey,
                    observesDynamicHeight: observesDynamicHeight,
                    view: { buildView(rowID, row.renderKey) }
                )
                if !wasMounted || contentChanged {
                    cellsNeedingLayout.insert(rowID)
                }

                if contentChanged || measuredHeightsByRowID[rowID] == nil {
                    let measured = cell.measuredHeight(forWidth: contentWidth, fallback: row.estimatedHeight)
                    if let previous = measuredHeightsByRowID[rowID] {
                        if abs(previous - measured) >= 0.5 {
                            measuredHeightsByRowID[rowID] = measured
                            heightChanged = true
                        }
                    } else {
                        measuredHeightsByRowID[rowID] = measured
                        if abs(rowFrames[index].height - measured) >= 0.5 {
                            heightChanged = true
                        }
                    }
                }
            }

            if heightChanged {
                rebuildLayoutFrames(viewportWidth: viewportWidth)
            }

            for index in range {
                let rowID = rows[index].id
                guard let cell = mountedCellsByRowID[rowID] else { continue }
                let frameEntry = rowFrames[index]
                let targetFrame = CGRect(
                    x: contentInsets.left,
                    y: frameEntry.y,
                    width: contentWidth,
                    height: frameEntry.height
                )
                let frameChanged = cell.frame != targetFrame
                if frameChanged {
                    cell.frame = targetFrame
                }
                if frameChanged || cellsNeedingLayout.contains(rowID) {
                    cell.layoutSubtreeIfNeeded()
                }
            }

            if !heightChanged || pass == 1 || visibleIndexRange(in: visibleRect) == range {
                break
            }
        }

        if measuredHeightsByRowID.count > max(rows.count * 2, 256) {
            let validIDs = Set(rows.map(\.id))
            measuredHeightsByRowID = measuredHeightsByRowID.filter { validIDs.contains($0.key) }
        }
    }

    private func reportGeometryIfChanged(visibleRect: CGRect) {
        guard let onScrollGeometryChanged else { return }
        let contentHeight = frame.height
        let visibleMaxY = visibleRect.maxY
        if let last = lastReportedGeometry,
           abs(last.contentHeight - contentHeight) < 0.5,
           abs(last.visibleMaxY - visibleMaxY) < 0.5
        {
            return
        }
        lastReportedGeometry = (contentHeight, visibleMaxY)
        onScrollGeometryChanged(contentHeight, visibleMaxY)
    }

    private func dequeueCell() -> AppKitVirtualizedListCellView<ID, RenderKey> {
        if let recycled = cellPool.popLast() {
            return recycled
        }
        return AppKitVirtualizedListCellView<ID, RenderKey>()
    }

    private func recycle(_ cell: AppKitVirtualizedListCellView<ID, RenderKey>) {
        cell.resetForReuse()
        if cellPool.count < Self.maxPooledCells {
            cellPool.append(cell)
        }
    }
}

// MARK: - NSScrollView Container

@MainActor
package final class AppKitVirtualizedListScrollView<ID: Hashable, RenderKey: Equatable>: NSScrollView {
    package let listDocumentView = AppKitVirtualizedListDocumentView<ID, RenderKey>()
    private var clipBoundsObserver: NSObjectProtocol?
    private var lastViewportSize: CGSize = .zero
    private var lastHandledScrollToBottomToken: UInt64 = 0
    private var pendingScrollToBottom = false
    private var pendingScrollToBottomAnimated = false

    var onUserWheelInteraction: (() -> Void)?

    init() {
        super.init(frame: .zero)
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        borderType = .noBorder
        drawsBackground = false
        scrollerStyle = .overlay
        contentView.postsBoundsChangedNotifications = true
        contentView.drawsBackground = false
        documentView = listDocumentView

        clipBoundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileViewport()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let clipBoundsObserver {
            NotificationCenter.default.removeObserver(clipBoundsObserver)
        }
    }

    override package func mouseMoved(with _: NSEvent) {
        // Absorb pointer movement at the scroll-view boundary so inner cell `NSHostingView`s
        // do not bubble `mouseMoved` up into ancestor SwiftUI `NSHostingView`s and trigger
        // recursive `HoverEventDispatcher` → `platformViewHitTest` traversals.
    }

    override package func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > 0.1 {
            onUserWheelInteraction?()
        }
        super.scrollWheel(with: event)
    }

    override package func layout() {
        super.layout()
        let size = contentView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        if abs(lastViewportSize.width - size.width) >= 0.5
            || abs(lastViewportSize.height - size.height) >= 0.5
            || listDocumentView.needsReconcileAfterLayout
            || abs(listDocumentView.frame.width - size.width) >= 0.5
        {
            lastViewportSize = size
            reconcileViewport()
            if pendingScrollToBottom {
                let animated = pendingScrollToBottomAnimated
                pendingScrollToBottom = false
                scrollToBottom(animated: animated)
            }
        }
    }

    package func reconcileViewport() {
        let viewportWidth = contentView.bounds.width > 0 ? contentView.bounds.width : bounds.width
        listDocumentView.reconcileForViewportChange(
            visibleRect: contentView.bounds,
            viewportWidth: viewportWidth
        )
    }

    func applyScrollToBottomIfNeeded(token: UInt64, animated: Bool, pinToBottom: Bool) {
        let tokenChanged = token != lastHandledScrollToBottomToken && token > 0
        if tokenChanged {
            lastHandledScrollToBottomToken = token
        }
        guard tokenChanged || pinToBottom else { return }
        guard contentView.bounds.height > 0 else {
            pendingScrollToBottom = true
            pendingScrollToBottomAnimated = animated && tokenChanged
            return
        }
        scrollToBottom(animated: animated && tokenChanged)
    }

    package func scrollToBottom(animated: Bool) {
        let clipHeight = contentView.bounds.height
        guard clipHeight > 0 else {
            pendingScrollToBottom = true
            pendingScrollToBottomAnimated = animated
            return
        }
        // Reconcile the tail region first so final row heights are measured before jumping.
        let estimatedBottomY = max(0, listDocumentView.frame.height - clipHeight)
        let targetOrigin = NSPoint(x: 0, y: estimatedBottomY)
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.allowsImplicitAnimation = true
                contentView.animator().setBoundsOrigin(targetOrigin)
            }
        } else {
            contentView.scroll(to: targetOrigin)
        }
        reflectScrolledClipView(contentView)
        reconcileViewport()

        // If measuring tail rows grew the document, snap cleanly to the true bottom.
        let finalBottomY = max(0, listDocumentView.frame.height - clipHeight)
        if abs(finalBottomY - contentView.bounds.origin.y) >= 1.0, !animated {
            contentView.scroll(to: NSPoint(x: 0, y: finalBottomY))
            reflectScrolledClipView(contentView)
            reconcileViewport()
        }
    }

    func scrollToTop() {
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }
}

// MARK: - NSViewRepresentable Bridge

/// Reusable AppKit virtualized list backed by `NSScrollView` and a bounded recycled cell pool.
/// Replaces SwiftUI `ScrollView { LazyVStack { ForEach(...) } }` for long transcripts and file lists.
package struct AppKitVirtualizedListView<ID: Hashable, RenderKey: Equatable>: NSViewRepresentable {
    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    @Environment(\.agentModePerfRecorder) private var perfRecorder

    package let resetToken: AnyHashable?
    package let rows: [AppKitVirtualizedListRow<ID, RenderKey>]
    package let contentInsets: NSEdgeInsets
    package let rowSpacing: CGFloat
    package let bottomPadding: CGFloat
    package let observesDynamicHeight: Bool
    package let pinToBottom: Bool
    package let scrollToBottomToken: UInt64
    package let scrollToBottomAnimated: Bool
    package let onScrollGeometryChanged: ((_ contentHeight: CGFloat, _ visibleMaxY: CGFloat) -> Void)?
    package let onUserWheelInteraction: (() -> Void)?
    package let buildRowView: (ID, RenderKey) -> AnyView

    package init(
        resetToken: AnyHashable? = nil,
        rows: [AppKitVirtualizedListRow<ID, RenderKey>],
        contentInsets: NSEdgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0),
        rowSpacing: CGFloat = 8,
        bottomPadding: CGFloat = 0,
        observesDynamicHeight: Bool = false,
        pinToBottom: Bool = false,
        scrollToBottomToken: UInt64 = 0,
        scrollToBottomAnimated: Bool = false,
        onScrollGeometryChanged: ((_ contentHeight: CGFloat, _ visibleMaxY: CGFloat) -> Void)? = nil,
        onUserWheelInteraction: (() -> Void)? = nil,
        buildRowView: @escaping (ID, RenderKey) -> AnyView
    ) {
        self.resetToken = resetToken
        self.rows = rows
        self.contentInsets = contentInsets
        self.rowSpacing = rowSpacing
        self.bottomPadding = bottomPadding
        self.observesDynamicHeight = observesDynamicHeight
        self.pinToBottom = pinToBottom
        self.scrollToBottomToken = scrollToBottomToken
        self.scrollToBottomAnimated = scrollToBottomAnimated
        self.onScrollGeometryChanged = onScrollGeometryChanged
        self.onUserWheelInteraction = onUserWheelInteraction
        self.buildRowView = buildRowView
    }

    package func makeNSView(context _: Context) -> AppKitVirtualizedListScrollView<ID, RenderKey> {
        let scrollView = AppKitVirtualizedListScrollView<ID, RenderKey>()
        wireCallbacks(on: scrollView)
        return scrollView
    }

    package func updateNSView(_ scrollView: AppKitVirtualizedListScrollView<ID, RenderKey>, context _: Context) {
        wireCallbacks(on: scrollView)
        let viewportWidth = scrollView.contentView.bounds.width > 0
            ? scrollView.contentView.bounds.width
            : scrollView.bounds.width
        let didReset = scrollView.listDocumentView.update(
            resetToken: resetToken,
            rows: rows,
            contentInsets: contentInsets,
            rowSpacing: rowSpacing,
            bottomPadding: bottomPadding,
            observesDynamicHeight: observesDynamicHeight,
            visibleRect: scrollView.contentView.bounds,
            viewportWidth: viewportWidth
        )
        if didReset, !pinToBottom, scrollToBottomToken == 0 {
            scrollView.scrollToTop()
            scrollView.reconcileViewport()
        }
        scrollView.applyScrollToBottomIfNeeded(
            token: scrollToBottomToken,
            animated: scrollToBottomAnimated,
            pinToBottom: pinToBottom
        )
    }

    package static func dismantleNSView(
        _ scrollView: AppKitVirtualizedListScrollView<ID, RenderKey>,
        coordinator _: ()
    ) {
        scrollView.listDocumentView.unmountAllCells()
    }

    private func wireCallbacks(on scrollView: AppKitVirtualizedListScrollView<ID, RenderKey>) {
        let currentFontPreset = fontPreset
        let currentPerfRecorder = perfRecorder
        let rowBuilder = buildRowView
        scrollView.listDocumentView.buildView = { id, key in
            AnyView(
                rowBuilder(id, key)
                    .environment(\.repoPromptFontScalePreset, currentFontPreset)
                    .environment(\.agentModePerfRecorder, currentPerfRecorder)
            )
        }
        scrollView.listDocumentView.onScrollGeometryChanged = onScrollGeometryChanged
        scrollView.onUserWheelInteraction = onUserWheelInteraction
    }
}
