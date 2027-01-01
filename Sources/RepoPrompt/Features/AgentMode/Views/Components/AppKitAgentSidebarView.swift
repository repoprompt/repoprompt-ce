import AppKit
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import SwiftUI

// MARK: - AppKit Virtualized Sidebar Model

enum AppKitSidebarRowID: Hashable {
    case ownerPending
    case emptyTabState
    case activeSectionHeader(AgentSidebarSectionID)
    case activeDateHeader(AgentSidebarActiveOccurrenceID)
    case activeRow(AgentSidebarActiveOccurrenceID)
    case archivedDividerAndHeader
    case archivedDateHeader(UUID)
    case archivedRow(UUID)
}

enum AppKitSidebarCellRenderKey: Equatable {
    case ownerPending(FontScalePreset)
    case emptyTabState(title: String, fontPreset: FontScalePreset)
    case activeSectionHeader(
        sectionID: AgentSidebarSectionID,
        title: String,
        rowCount: Int,
        isCollapsed: Bool,
        isFirst: Bool,
        containsActive: Bool,
        attentionCount: Int,
        subtitleBadge: String?,
        dropEdge: AgentSidebarDropEdge?,
        isToggleDisabled: Bool,
        allowsDirectMutations: Bool,
        canDragGroup: Bool,
        canDrop: Bool,
        sortMode: AgentSidebarSortMode,
        hasManualOrder: Bool,
        availableSectionIDs: [AgentSidebarSectionID],
        collapsedSections: Set<AgentSidebarSectionID>,
        fontPreset: FontScalePreset
    )
    case activeDateHeader(title: String, isFirst: Bool, fontPreset: FontScalePreset)
    case activeRow(
        model: AgentSidebarActiveRowModel,
        allowsDragReorder: Bool,
        dropEdge: AgentSidebarDropEdge?,
        fontPreset: FontScalePreset,
        windowIsPresentationVisible: Bool
    )
    case archivedDividerAndHeader(
        count: Int,
        isCollapsed: Bool,
        isToggleDisabled: Bool,
        allowsDirectMutations: Bool,
        isClearing: Bool,
        showingClearConfirmation: Bool,
        fontPreset: FontScalePreset
    )
    case archivedDateHeader(title: String, isFirst: Bool, fontPreset: FontScalePreset)
    case archivedRow(model: AgentSidebarArchivedRowModel)
}

enum AppKitSidebarRowDescriptor {
    case ownerPending
    case emptyTabState(title: String)
    case activeSectionHeader(item: AgentSidebarRenderedActiveRow, sectionID: AgentSidebarSectionID)
    case activeDateHeader(item: AgentSidebarRenderedActiveRow)
    case activeRow(item: AgentSidebarRenderedActiveRow, allowsDragReorder: Bool)
    case archivedDividerAndHeader(
        count: Int,
        isCollapsed: Bool,
        isToggleDisabled: Bool,
        allowsDirectMutations: Bool,
        isClearing: Bool
    )
    case archivedDateHeader(stashedID: UUID, title: String, isFirst: Bool)
    case archivedRow(item: AgentSidebarRenderedArchivedRow)

    var id: AppKitSidebarRowID {
        switch self {
        case .ownerPending:
            .ownerPending
        case .emptyTabState:
            .emptyTabState
        case let .activeSectionHeader(_, sectionID):
            .activeSectionHeader(sectionID)
        case let .activeDateHeader(item):
            .activeDateHeader(item.id)
        case let .activeRow(item, _):
            .activeRow(item.id)
        case .archivedDividerAndHeader:
            .archivedDividerAndHeader
        case let .archivedDateHeader(stashedID, _, _):
            .archivedDateHeader(stashedID)
        case let .archivedRow(item):
            .archivedRow(item.row.stashed.id)
        }
    }

    func estimatedHeight(fontPreset: FontScalePreset) -> CGFloat {
        switch self {
        case .ownerPending:
            fontPreset.scaledClamped(28, min: 26, max: 36)
        case .emptyTabState:
            fontPreset.scaledClamped(32, min: 30, max: 40)
        case let .activeSectionHeader(item, _):
            item.isFirstHeader
                ? fontPreset.scaledClamped(24, min: 22, max: 32)
                : fontPreset.scaledClamped(36, min: 32, max: 46)
        case let .activeDateHeader(item):
            item.isFirstHeader
                ? fontPreset.scaledClamped(22, min: 20, max: 30)
                : fontPreset.scaledClamped(34, min: 30, max: 44)
        case .activeRow:
            fontPreset.scaledClamped(34, min: 30, max: 44)
        case .archivedDividerAndHeader:
            fontPreset.scaledClamped(44, min: 40, max: 56)
        case let .archivedDateHeader(_, _, isFirst):
            isFirst
                ? fontPreset.scaledClamped(22, min: 20, max: 30)
                : fontPreset.scaledClamped(34, min: 30, max: 44)
        case .archivedRow:
            fontPreset.scaledClamped(36, min: 32, max: 46)
        }
    }
}

// MARK: - Cell Provider

@MainActor
struct AppKitSidebarCellBuildResult {
    let renderKey: AppKitSidebarCellRenderKey
    let view: () -> AnyView
    let activeAppearance: (occurrenceID: AgentSidebarActiveOccurrenceID, session: AgentModeViewModel.SidebarSession, renderedFacts: AgentSidebarRowOversightFacts)?
}

// MARK: - Recycled Cell View

/// Reusable AppKit cell wrapping `NSHostingController<AnyView>` for a single visible sidebar row.
/// Keeps `NSHostingController` alive across updates so mounted rows preserve native `NSView`
/// identity (including `StableMenuContextView` during presses) and skips SwiftUI body evaluation
/// completely whenever `lastRenderKey == renderKey`.
@MainActor
final class AppKitSidebarRowCellView: NSView {
    var rowID: AppKitSidebarRowID?
    var lastRenderKey: AppKitSidebarCellRenderKey?
    var configuredWidth: CGFloat = 0
    var activeOccurrenceID: AgentSidebarActiveOccurrenceID?

    private let hostingController: NSHostingController<AnyView>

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

    /// Reconfigures the hosted SwiftUI subtree only when `renderKey` or row identity changed.
    /// Returns `true` when the hosted content actually changed and should be re-measured.
    @discardableResult
    func configure(
        rowID: AppKitSidebarRowID,
        width: CGFloat,
        renderKey: AppKitSidebarCellRenderKey,
        view: () -> AnyView
    ) -> Bool {
        let needsUpdate = self.rowID != rowID || lastRenderKey != renderKey
        self.rowID = rowID
        if needsUpdate {
            lastRenderKey = renderKey
            configuredWidth = width
            hostingController.rootView = view()
            return true
        }
        if abs(configuredWidth - width) >= 0.5 {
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
        guard fitted.height.isFinite, fitted.height > 0 else { return fallback }
        return max(16, fitted.height.rounded(.up))
    }

    func resetForReuse() {
        rowID = nil
        lastRenderKey = nil
        configuredWidth = 0
        activeOccurrenceID = nil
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
final class AppKitSidebarDocumentView: NSView {
    private static let viewportOverscan: CGFloat = 120
    private static let maxPooledCells = 16

    private var rows: [AppKitSidebarRowDescriptor] = []
    private var rowFrames: [(y: CGFloat, height: CGFloat)] = []
    private var measuredHeightsByRowID: [AppKitSidebarRowID: CGFloat] = [:]
    private var measuredWidth: CGFloat = 0
    private var fontPreset: FontScalePreset = .normal
    private var horizontalPadding: CGFloat = 10
    private var rowSpacing: CGFloat = 2
    private var currentWorkspaceID: UUID?

    private var mountedCellsByRowID: [AppKitSidebarRowID: AppKitSidebarRowCellView] = [:]
    private var cellPool: [AppKitSidebarRowCellView] = []
    private var isReconciling = false
    private(set) var needsReconcileAfterLayout = false

    var mountedRowCount: Int {
        mountedCellsByRowID.count
    }

    var totalRowCount: Int {
        rows.count
    }

    var buildCell: ((AppKitSidebarRowDescriptor, CGFloat) -> AppKitSidebarCellBuildResult)?
    var onActiveRowAppeared: ((AgentSidebarActiveOccurrenceID, AgentModeViewModel.SidebarSession, AgentSidebarRowOversightFacts) -> Bool)?
    var onActiveRowDisappeared: ((AgentSidebarActiveOccurrenceID) -> Void)?
    var onAppearanceDriftDetected: (() -> Void)?

    override var isFlipped: Bool {
        true
    }

    func update(
        workspaceID: UUID?,
        rows: [AppKitSidebarRowDescriptor],
        fontPreset: FontScalePreset,
        horizontalPadding: CGFloat,
        rowSpacing: CGFloat,
        visibleRect: CGRect,
        viewportWidth: CGFloat
    ) -> Bool {
        let workspaceChanged = currentWorkspaceID != workspaceID
        if workspaceChanged {
            currentWorkspaceID = workspaceID
            measuredHeightsByRowID.removeAll(keepingCapacity: true)
            unmountAllCells()
        }
        if self.fontPreset != fontPreset {
            self.fontPreset = fontPreset
            measuredHeightsByRowID.removeAll(keepingCapacity: true)
        }
        self.rows = rows
        self.horizontalPadding = horizontalPadding
        self.rowSpacing = rowSpacing

        let contentWidth = max(0, viewportWidth - horizontalPadding * 2)
        if contentWidth > 0, abs(measuredWidth - contentWidth) >= 0.5 {
            measuredWidth = contentWidth
            measuredHeightsByRowID.removeAll(keepingCapacity: true)
        }

        guard viewportWidth > 0, visibleRect.height > 0 else {
            needsReconcileAfterLayout = true
            return workspaceChanged
        }

        needsReconcileAfterLayout = false
        rebuildLayoutFrames(viewportWidth: viewportWidth)
        reconcileVisibleCells(in: visibleRect, viewportWidth: viewportWidth)
        return workspaceChanged
    }

    func reconcileForViewportChange(visibleRect: CGRect, viewportWidth: CGFloat) {
        guard viewportWidth > 0, visibleRect.height > 0 else {
            needsReconcileAfterLayout = true
            return
        }
        let contentWidth = max(0, viewportWidth - horizontalPadding * 2)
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
    }

    func unmountAllCells() {
        for cell in mountedCellsByRowID.values {
            if let occurrenceID = cell.activeOccurrenceID {
                onActiveRowDisappeared?(occurrenceID)
            }
            cell.removeFromSuperview()
            recycle(cell)
        }
        mountedCellsByRowID.removeAll(keepingCapacity: true)
    }

    private func rebuildLayoutFrames(viewportWidth: CGFloat) {
        rowFrames.removeAll(keepingCapacity: true)
        rowFrames.reserveCapacity(rows.count)
        var y: CGFloat = 0
        for (index, row) in rows.enumerated() {
            let height = measuredHeightsByRowID[row.id] ?? row.estimatedHeight(fontPreset: fontPreset)
            rowFrames.append((y: y, height: height))
            y += height
            if index + 1 < rows.count {
                y += rowSpacing
            }
        }
        let targetHeight = max(y, enclosingScrollView?.contentView.bounds.height ?? 0)
        let targetWidth = max(viewportWidth, 0)
        if abs(frame.width - targetWidth) >= 0.5 || abs(frame.height - targetHeight) >= 0.5 {
            setFrameSize(NSSize(width: targetWidth, height: targetHeight))
        }
    }

    private func visibleIndexRange(in visibleRect: CGRect) -> Range<Int> {
        guard !rowFrames.isEmpty else { return 0 ..< 0 }
        let effectiveRect: CGRect = if visibleRect.height > 0 {
            visibleRect
        } else {
            CGRect(x: 0, y: 0, width: max(visibleRect.width, 240), height: 600)
        }
        let minY = max(0, effectiveRect.minY - Self.viewportOverscan)
        let maxY = effectiveRect.maxY + Self.viewportOverscan

        // Binary search for first row whose bottom >= minY.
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

        // Binary search for first row whose top > maxY.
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

        guard let buildCell else { return }
        let contentWidth = max(1, viewportWidth - horizontalPadding * 2)
        var appearanceDrifted = false

        // At most two passes: if first-time measurement changes row heights enough to shift the
        // visible index range, the second pass mounts newly exposed rows without blank gaps.
        for pass in 0 ..< 2 {
            let range = visibleIndexRange(in: visibleRect)

            var desiredIDs = Set<AppKitSidebarRowID>()
            desiredIDs.reserveCapacity(range.count)
            for index in range {
                desiredIDs.insert(rows[index].id)
            }

            // Unmount cells that left the viewport or were removed from the data set.
            if !mountedCellsByRowID.isEmpty {
                var toRemove: [AppKitSidebarRowID] = []
                for id in mountedCellsByRowID.keys where !desiredIDs.contains(id) {
                    toRemove.append(id)
                }
                for id in toRemove {
                    if let cell = mountedCellsByRowID.removeValue(forKey: id) {
                        if let occurrenceID = cell.activeOccurrenceID {
                            onActiveRowDisappeared?(occurrenceID)
                        }
                        cell.removeFromSuperview()
                        recycle(cell)
                    }
                }
            }

            var heightChanged = false
            var cellsNeedingLayout: Set<AppKitSidebarRowID> = []

            for index in range {
                let descriptor = rows[index]
                let rowID = descriptor.id
                let built = buildCell(descriptor, contentWidth)
                let wasMounted = mountedCellsByRowID[rowID] != nil
                let cell: AppKitSidebarRowCellView
                if let existing = mountedCellsByRowID[rowID] {
                    cell = existing
                } else {
                    cell = dequeueCell()
                    mountedCellsByRowID[rowID] = cell
                    addSubview(cell)
                }

                let contentChanged = cell.configure(
                    rowID: rowID,
                    width: contentWidth,
                    renderKey: built.renderKey,
                    view: built.view
                )
                if !wasMounted || contentChanged {
                    cellsNeedingLayout.insert(rowID)
                }
                if let activeAppearance = built.activeAppearance {
                    cell.activeOccurrenceID = activeAppearance.occurrenceID
                    if !wasMounted {
                        if onActiveRowAppeared?(
                            activeAppearance.occurrenceID,
                            activeAppearance.session,
                            activeAppearance.renderedFacts
                        ) == true {
                            appearanceDrifted = true
                        }
                    }
                } else {
                    cell.activeOccurrenceID = nil
                }

                if contentChanged || measuredHeightsByRowID[rowID] == nil {
                    let fallback = descriptor.estimatedHeight(fontPreset: fontPreset)
                    let measured = cell.measuredHeight(forWidth: contentWidth, fallback: fallback)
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

            // Position all mounted visible cells using final layout frames.
            for index in range {
                let rowID = rows[index].id
                guard let cell = mountedCellsByRowID[rowID] else { continue }
                let frameEntry = rowFrames[index]
                let targetFrame = CGRect(
                    x: horizontalPadding,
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

        // Prune height cache for removed rows when data shrinks significantly.
        if measuredHeightsByRowID.count > max(rows.count * 2, 256) {
            let validIDs = Set(rows.map(\.id))
            measuredHeightsByRowID = measuredHeightsByRowID.filter { validIDs.contains($0.key) }
        }

        if appearanceDrifted {
            onAppearanceDriftDetected?()
        }
    }

    private func dequeueCell() -> AppKitSidebarRowCellView {
        if let recycled = cellPool.popLast() {
            return recycled
        }
        return AppKitSidebarRowCellView()
    }

    private func recycle(_ cell: AppKitSidebarRowCellView) {
        cell.resetForReuse()
        if cellPool.count < Self.maxPooledCells {
            cellPool.append(cell)
        }
    }
}

// MARK: - NSScrollView Container

@MainActor
final class AppKitSidebarScrollView: NSScrollView {
    let sidebarDocumentView = AppKitSidebarDocumentView()
    private var clipBoundsObserver: NSObjectProtocol?
    private var lastViewportSize: CGSize = .zero

    init() {
        super.init(frame: .zero)
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        borderType = .noBorder
        drawsBackground = false
        scrollerStyle = .overlay
        contentView.postsBoundsChangedNotifications = true
        documentView = sidebarDocumentView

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

    override func mouseMoved(with _: NSEvent) {
        // Absorb mouse-move events at the scroll-view boundary. Cell `NSHostingView`s already
        // process hover via their own tracking areas before forwarding up the responder chain;
        // letting `mouseMoved` bubble into outer SwiftUI `NSHostingView`s triggers redundant
        // `HoverEventDispatcher` → `NSViewResponder.platformViewHitTest` traversals back down
        // through `NSSplitView`, `NSScrollView`, and every mounted cell.
    }

    override func layout() {
        super.layout()
        let size = contentView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        if abs(lastViewportSize.width - size.width) >= 0.5
            || abs(lastViewportSize.height - size.height) >= 0.5
            || sidebarDocumentView.needsReconcileAfterLayout
            || abs(sidebarDocumentView.frame.width - size.width) >= 0.5
        {
            lastViewportSize = size
            reconcileViewport()
        }
    }

    func scrollToTop() {
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }

    func reconcileViewport() {
        let viewportWidth = contentView.bounds.width > 0 ? contentView.bounds.width : bounds.width
        sidebarDocumentView.reconcileForViewportChange(
            visibleRect: contentView.bounds,
            viewportWidth: viewportWidth
        )
    }
}

// MARK: - NSViewRepresentable Bridge

struct AppKitAgentSidebarView: NSViewRepresentable {
    let workspaceID: UUID?
    let rows: [AppKitSidebarRowDescriptor]
    let fontPreset: FontScalePreset
    let horizontalPadding: CGFloat
    let rowSpacing: CGFloat
    let buildCell: (AppKitSidebarRowDescriptor, CGFloat) -> AppKitSidebarCellBuildResult
    let onActiveRowAppeared: (AgentSidebarActiveOccurrenceID, AgentModeViewModel.SidebarSession, AgentSidebarRowOversightFacts) -> Bool
    let onActiveRowDisappeared: (AgentSidebarActiveOccurrenceID) -> Void
    let onAppearanceDriftDetected: () -> Void

    func makeNSView(context _: Context) -> AppKitSidebarScrollView {
        let scrollView = AppKitSidebarScrollView()
        wireCallbacks(on: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: AppKitSidebarScrollView, context _: Context) {
        wireCallbacks(on: scrollView)
        let viewportWidth = scrollView.contentView.bounds.width > 0
            ? scrollView.contentView.bounds.width
            : scrollView.bounds.width
        let workspaceChanged = scrollView.sidebarDocumentView.update(
            workspaceID: workspaceID,
            rows: rows,
            fontPreset: fontPreset,
            horizontalPadding: horizontalPadding,
            rowSpacing: rowSpacing,
            visibleRect: scrollView.contentView.bounds,
            viewportWidth: viewportWidth
        )
        if workspaceChanged {
            scrollView.scrollToTop()
            scrollView.reconcileViewport()
        }
    }

    static func dismantleNSView(_ scrollView: AppKitSidebarScrollView, coordinator _: ()) {
        scrollView.sidebarDocumentView.unmountAllCells()
    }

    private func wireCallbacks(on scrollView: AppKitSidebarScrollView) {
        scrollView.sidebarDocumentView.buildCell = buildCell
        scrollView.sidebarDocumentView.onActiveRowAppeared = onActiveRowAppeared
        scrollView.sidebarDocumentView.onActiveRowDisappeared = onActiveRowDisappeared
        scrollView.sidebarDocumentView.onAppearanceDriftDetected = onAppearanceDriftDetected
    }
}
