import AppKit
import RepoPromptInstrumentation
import SwiftUI

// MARK: - Virtualized Row Descriptor

/// Lightweight row descriptor passed into `AppKitVirtualizedListView`.
/// An unchanged render key lets the list keep the existing hosted view while its
/// width and presentation stay the same. SwiftUI still observes changes within the row.
package struct AppKitVirtualizedListRow<ID: Hashable, RenderKey: Equatable> {
    package let id: ID
    package let renderKey: RenderKey
    package let estimatedHeight: CGFloat
    package let anchorsReadingPosition: Bool

    package init(
        id: ID,
        renderKey: RenderKey,
        estimatedHeight: CGFloat = 64,
        anchorsReadingPosition: Bool = true
    ) {
        self.id = id
        self.renderKey = renderKey
        self.estimatedHeight = estimatedHeight
        self.anchorsReadingPosition = anchorsReadingPosition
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
            let rawContent = AnyView(view().id(rowID))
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

/// Hosted rows have their own SwiftUI roots. Refresh them when inherited presentation changes.
private struct AppKitListAppearance: Equatable {
    let preset: FontScalePreset
    let font: Font?
    let presented: Bool
    let scheme: ColorScheme
    let enabled: Bool
    let dates: Bool
    let today: Date?
    let calendar: Calendar
    let locale: Locale
}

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
    private var geometryTask: Task<Void, Never>?
    private var continuationTask: Task<Void, Never>?
    private var isPinned = false
    private var pendingJump = false
    private var pendingReset = false
    private var lastScrollToken: UInt64 = 0
    private var listAppearance: AppKitListAppearance?
    private var viewportHeight: CGFloat = 0

    private enum Anchor {
        case top
        case bottom
        case reading(ID, offset: CGFloat)
    }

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

    fileprivate func update(
        resetToken: AnyHashable?,
        rows: [AppKitVirtualizedListRow<ID, RenderKey>],
        contentInsets: NSEdgeInsets,
        rowSpacing: CGFloat,
        bottomPadding: CGFloat,
        observesDynamicHeight: Bool,
        appearance: AppKitListAppearance,
        pinToBottom: Bool,
        scrollToBottomToken: UInt64
    ) {
        let anchor = readingAnchor()
        if currentResetToken != resetToken {
            clearContent()
            currentResetToken = resetToken
            pendingReset = true
        }
        if listAppearance != appearance || self.observesDynamicHeight != observesDynamicHeight {
            listAppearance = appearance
            measuredHeightsByRowID.removeAll(keepingCapacity: true)
            for cell in mountedCellsByRowID.values {
                cell.lastRenderKey = nil
            }
        }
        self.rows = rows
        self.contentInsets = contentInsets
        self.rowSpacing = rowSpacing
        self.bottomPadding = bottomPadding
        self.observesDynamicHeight = observesDynamicHeight
        isPinned = pinToBottom
        if scrollToBottomToken != lastScrollToken {
            lastScrollToken = scrollToBottomToken
            pendingJump = scrollToBottomToken != 0
        }
        reconcile(rebuild: true, preserving: anchor)
    }

    func requestBottom() {
        pendingJump = true
        reconcile(rebuild: true)
    }

    func stopFollowing() {
        isPinned = false
        pendingJump = false
        pendingReset = false
    }

    func reconcileForViewportChange() {
        reconcile(rebuild: needsReconcileAfterLayout)
    }

    private func readingAnchor() -> Anchor? {
        guard let clip = enclosingScrollView?.contentView else { return nil }
        var first = visibleIndexRange(in: clip.bounds, overscan: 0).lowerBound
        if clip.bounds.minY <= 0, rows.first?.anchorsReadingPosition != false { return .top }
        // A leading paging control can stay visible while older messages are
        // inserted after it. Anchor the first message below that control.
        while first < rows.count, !rows[first].anchorsReadingPosition {
            first += 1
        }
        guard first < rowFrames.count, first < rows.count else { return nil }
        return .reading(rows[first].id, offset: clip.bounds.minY - rowFrames[first].y)
    }

    private func reconcile(rebuild: Bool, preserving previous: Anchor? = nil) {
        guard !isReconciling, buildView != nil, let clip = enclosingScrollView?.contentView else { return }
        let size = clip.bounds.size
        let contentWidth = size.width - contentInsets.left - contentInsets.right
        guard contentWidth > 0, size.height > 0 else {
            needsReconcileAfterLayout = true
            return
        }
        isReconciling = true
        defer { isReconciling = false }
        let anchor: Anchor? = if pendingJump || isPinned {
            .bottom
        } else if pendingReset {
            .top
        } else {
            previous ?? readingAnchor()
        }
        let widthChanged = abs(measuredWidth - contentWidth) >= 0.5
        if widthChanged {
            measuredWidth = contentWidth
            measuredHeightsByRowID.removeAll(keepingCapacity: true)
        }
        if rebuild || needsReconcileAfterLayout || widthChanged || abs(viewportHeight - size.height) >= 0.5 {
            viewportHeight = size.height
            rebuildLayoutFrames(in: clip, preserving: anchor)
        }
        let refreshRows = rebuild || needsReconcileAfterLayout || widthChanged
        needsReconcileAfterLayout = false
        pendingReset = false
        reconcileVisibleCells(in: clip, contentWidth: contentWidth, preserving: anchor, refreshRows: refreshRows)
        scheduleGeometryReport()
    }

    func detach() {
        buildView = nil
        onScrollGeometryChanged = nil
        clearContent()
        currentResetToken = nil
        listAppearance = nil
    }

    private func clearContent() {
        geometryTask?.cancel()
        geometryTask = nil
        continuationTask?.cancel()
        continuationTask = nil
        lastReportedGeometry = nil
        lastScrollToken = 0
        stopFollowing()
        measuredHeightsByRowID.removeAll(keepingCapacity: true)
        rows = []
        rowFrames = []
        needsReconcileAfterLayout = false
        unmountAllCells()
    }

    private func unmountAllCells() {
        for cell in mountedCellsByRowID.values {
            cell.removeFromSuperview()
            recycle(cell)
        }
        mountedCellsByRowID.removeAll(keepingCapacity: true)
    }

    private func handleDynamicHeightChange(rowID: ID, newHeight: CGFloat) {
        guard mountedCellsByRowID[rowID] != nil else { return }
        if let previous = measuredHeightsByRowID[rowID], abs(previous - newHeight) < 1 { return }
        measuredHeightsByRowID[rowID] = newHeight
        // Height observations come from nested SwiftUI layout. Coalesce them outside that pass.
        scheduleContinuation()
    }

    private func rebuildLayoutFrames(in clip: NSClipView, preserving anchor: Anchor?) {
        var targetY = clip.bounds.minY
        rowFrames.removeAll(keepingCapacity: true)
        rowFrames.reserveCapacity(rows.count)
        var y = contentInsets.top
        for (index, row) in rows.enumerated() {
            let height = measuredHeightsByRowID[row.id] ?? max(16, row.estimatedHeight)
            if case let .reading(id, offset) = anchor, row.id == id {
                targetY = y + min(offset, height - 1)
            }
            rowFrames.append((y: y, height: height))
            y += height
            if index + 1 < rows.count {
                y += rowSpacing
            }
        }
        y += contentInsets.bottom + bottomPadding
        let size = NSSize(width: clip.bounds.width, height: max(y, clip.bounds.height))
        if frame.size != size {
            setFrameSize(size)
        }
        let maxY = max(0, frame.height - clip.bounds.height)
        if case .bottom = anchor { targetY = maxY }
        if case .top = anchor { targetY = 0 }
        targetY = min(max(0, targetY), maxY)
        if abs(targetY - clip.bounds.minY) >= 0.5 {
            clip.scroll(to: NSPoint(x: 0, y: targetY))
            enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    private func visibleIndexRange(in visibleRect: CGRect, overscan: CGFloat) -> Range<Int> {
        guard !rowFrames.isEmpty else { return 0 ..< 0 }
        let minY = max(0, visibleRect.minY - overscan)
        let maxY = visibleRect.maxY + overscan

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

    private func reconcileVisibleCells(
        in clip: NSClipView,
        contentWidth: CGFloat,
        preserving anchor: Anchor?,
        refreshRows: Bool
    ) {
        guard let buildView else { return }
        // Each measurement can expose more rows. Bound synchronous work, then continue
        // on the next main-actor turn if the newly visible range is still incomplete.
        for pass in 0 ..< 3 {
            let range = visibleIndexRange(in: clip.bounds, overscan: Self.viewportOverscan)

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
                let cell: AppKitVirtualizedListCellView<ID, RenderKey>
                if let existing = mountedCellsByRowID[rowID] {
                    // Scrolling alone cannot change a mounted message's render key.
                    guard refreshRows, pass == 0 else { continue }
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
                if contentChanged {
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
                rebuildLayoutFrames(in: clip, preserving: anchor)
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

            if !heightChanged || visibleIndexRange(in: clip.bounds, overscan: Self.viewportOverscan) == range {
                pendingJump = false
                break
            }
            if pass == 2 { scheduleContinuation() }
        }

        if measuredHeightsByRowID.count > max(rows.count * 2, 256) {
            let validIDs = Set(rows.map(\.id))
            measuredHeightsByRowID = measuredHeightsByRowID.filter { validIDs.contains($0.key) }
        }
    }

    private func scheduleContinuation() {
        guard continuationTask == nil else { return }
        continuationTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            continuationTask = nil
            reconcile(rebuild: true)
        }
    }

    /// Do not publish transient measurements or mutate SwiftUI state inside updateNSView.
    private func scheduleGeometryReport() {
        guard onScrollGeometryChanged != nil, geometryTask == nil else { return }
        geometryTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            geometryTask = nil
            guard continuationTask == nil, let clip = enclosingScrollView?.contentView else { return }
            let contentHeight = frame.height
            let visibleMaxY = clip.bounds.maxY
            if let last = lastReportedGeometry,
               abs(last.contentHeight - contentHeight) < 0.5,
               abs(last.visibleMaxY - visibleMaxY) < 0.5
            {
                return
            }
            lastReportedGeometry = (contentHeight, visibleMaxY)
            onScrollGeometryChanged?(contentHeight, visibleMaxY)
        }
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
    private var liveScrollObserver: NSObjectProtocol?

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
        liveScrollObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification, object: self, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.userDidScroll() }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let clipBoundsObserver { NotificationCenter.default.removeObserver(clipBoundsObserver) }
        if let liveScrollObserver { NotificationCenter.default.removeObserver(liveScrollObserver) }
    }

    func detach() {
        if let clipBoundsObserver { NotificationCenter.default.removeObserver(clipBoundsObserver) }
        if let liveScrollObserver { NotificationCenter.default.removeObserver(liveScrollObserver) }
        clipBoundsObserver = nil
        liveScrollObserver = nil
        onUserWheelInteraction = nil
        listDocumentView.detach()
    }

    override package func mouseMoved(with _: NSEvent) {
        // Absorb pointer movement at the scroll-view boundary so inner cell `NSHostingView`s
        // do not bubble `mouseMoved` up into ancestor SwiftUI `NSHostingView`s and trigger
        // recursive `HoverEventDispatcher` → `platformViewHitTest` traversals.
    }

    override package func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > 0.1 {
            userDidScroll()
        }
        super.scrollWheel(with: event)
    }

    private func userDidScroll() {
        listDocumentView.stopFollowing()
        onUserWheelInteraction?()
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
        }
    }

    package func reconcileViewport() {
        listDocumentView.reconcileForViewportChange()
    }

    package func scrollToBottom() {
        listDocumentView.requestBottom()
    }
}

// MARK: - NSViewRepresentable Bridge

/// Reusable AppKit virtualized list backed by `NSScrollView` and a bounded recycled cell pool.
/// Replaces SwiftUI `ScrollView { LazyVStack { ForEach(...) } }` for long transcripts and file lists.
package struct AppKitVirtualizedListView<ID: Hashable, RenderKey: Equatable>: NSViewRepresentable {
    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    @Environment(\.font) private var font
    @Environment(\.windowIsPresentationVisible) private var presented
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.showDatesInMessageTimestamps) private var showDates
    @Environment(\.messageTimestampNow) private var timestampNow
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale

    package let resetToken: AnyHashable?
    package let rows: [AppKitVirtualizedListRow<ID, RenderKey>]
    package let contentInsets: NSEdgeInsets
    package let rowSpacing: CGFloat
    package let bottomPadding: CGFloat
    package let observesDynamicHeight: Bool
    package let pinToBottom: Bool
    package let scrollToBottomToken: UInt64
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
        let appearance = AppKitListAppearance(
            preset: fontPreset, font: font, presented: presented,
            scheme: colorScheme, enabled: isEnabled, dates: showDates,
            today: showDates ? timestampNow : nil, calendar: calendar, locale: locale
        )
        scrollView.listDocumentView.update(
            resetToken: resetToken,
            rows: rows,
            contentInsets: contentInsets,
            rowSpacing: rowSpacing,
            bottomPadding: bottomPadding,
            observesDynamicHeight: observesDynamicHeight,
            appearance: appearance,
            pinToBottom: pinToBottom,
            scrollToBottomToken: scrollToBottomToken
        )
    }

    package static func dismantleNSView(
        _ scrollView: AppKitVirtualizedListScrollView<ID, RenderKey>,
        coordinator _: ()
    ) {
        scrollView.detach()
    }

    private func wireCallbacks(on scrollView: AppKitVirtualizedListScrollView<ID, RenderKey>) {
        let currentFontPreset = fontPreset
        let currentFont = font
        let currentPresentation = presented
        let currentPerfRecorder = perfRecorder
        let rowBuilder = buildRowView
        let scheme = colorScheme
        let enabled = isEnabled
        let dates = showDates
        let now = timestampNow
        let currentCalendar = calendar
        let currentLocale = locale
        scrollView.listDocumentView.buildView = { id, key in
            AnyView(
                rowBuilder(id, key)
                    .environment(\.repoPromptFontScalePreset, currentFontPreset)
                    .font(currentFont)
                    .environment(\.windowIsPresentationVisible, currentPresentation)
                    .environment(\.agentModePerfRecorder, currentPerfRecorder)
                    .environment(\.colorScheme, scheme)
                    .environment(\.isEnabled, enabled)
                    .environment(\.showDatesInMessageTimestamps, dates)
                    .environment(\.messageTimestampNow, now)
                    .environment(\.calendar, currentCalendar)
                    .environment(\.locale, currentLocale)
            )
        }
        scrollView.listDocumentView.onScrollGeometryChanged = onScrollGeometryChanged
        scrollView.onUserWheelInteraction = onUserWheelInteraction
    }
}
