import AppKit
import RepoPromptAgentRuntime
import RepoPromptDesignSystem
import SwiftUI

// MARK: - AppKit Virtualized Sidebar Model

enum AppKitSidebarRowID: Hashable {
    case ownerPending
    case emptyTabState
    case activeSectionHeader(AgentSidebarSectionID, AgentSidebarActiveOccurrenceID)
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
        case let .activeSectionHeader(item, sectionID):
            // A restore can split one date bucket across several noncontiguous headers.
            .activeSectionHeader(sectionID, item.id)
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
enum AppKitSidebarCellContent {
    case hosted(() -> AnyView)
    case dateHeader(title: String, isFirst: Bool, fontPreset: FontScalePreset)
    case message(
        title: String,
        showsProgress: Bool,
        leadingInset: CGFloat,
        trailingPadding: CGFloat,
        verticalPadding: CGFloat,
        fontPreset: FontScalePreset
    )
    case archivedRow(
        model: AgentSidebarArchivedRowModel,
        fontPreset: FontScalePreset,
        actions: AgentSidebarActiveRowActions
    )

    var cellKind: AppKitSidebarCellKind {
        switch self {
        case .hosted: .hosted
        case .dateHeader: .dateHeader
        case .message: .message
        case .archivedRow: .archivedRow
        }
    }
}

@MainActor
struct AppKitSidebarCellBuildResult {
    let renderKey: AppKitSidebarCellRenderKey
    let content: AppKitSidebarCellContent
    let activeAppearance: (occurrenceID: AgentSidebarActiveOccurrenceID, session: AgentModeViewModel.SidebarSession, renderedFacts: AgentSidebarRowOversightFacts)?

    init(
        renderKey: AppKitSidebarCellRenderKey,
        content: AppKitSidebarCellContent,
        activeAppearance: (occurrenceID: AgentSidebarActiveOccurrenceID, session: AgentModeViewModel.SidebarSession, renderedFacts: AgentSidebarRowOversightFacts)?
    ) {
        self.renderKey = renderKey
        self.content = content
        self.activeAppearance = activeAppearance
    }

    init(
        renderKey: AppKitSidebarCellRenderKey,
        view: @escaping () -> AnyView,
        activeAppearance: (occurrenceID: AgentSidebarActiveOccurrenceID, session: AgentModeViewModel.SidebarSession, renderedFacts: AgentSidebarRowOversightFacts)?
    ) {
        self.renderKey = renderKey
        content = .hosted(view)
        self.activeAppearance = activeAppearance
    }
}

// MARK: - Recycled Hosted Cell View

/// Reusable AppKit cell wrapping `NSHostingController<AnyView>` for complex sidebar rows
/// (active rows with drag-and-drop/oversight menus, section headers).
/// Keeps `NSHostingController` alive across updates so mounted rows preserve native `NSView`
/// identity (including `StableMenuContextView` during presses) and skips SwiftUI body evaluation
/// completely whenever `lastRenderKey == renderKey`.
@MainActor
final class AppKitSidebarRowCellView: NSView, AppKitSidebarCellView {
    let cellKind: AppKitSidebarCellKind = .hosted
    var rowID: AppKitSidebarRowID?
    var lastRenderKey: AppKitSidebarCellRenderKey?
    private var configuredWidth: CGFloat = 0
    private var lifetime: UInt64 = 0
    var contentRevision: UInt64?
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
        content: AppKitSidebarCellContent
    ) -> Bool {
        let needsUpdate = self.rowID != rowID || lastRenderKey != renderKey
        if self.rowID != rowID { lifetime &+= 1 }
        self.rowID = rowID
        if needsUpdate {
            guard case let .hosted(view) = content else { return false }
            lastRenderKey = renderKey
            configuredWidth = width
            // Preserve a press on an updated row, but never reuse its local state for a new occupant.
            let identity = lifetime
            hostingController.rootView = AnyView(
                view()
                    .id(identity)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] height in
                        guard let self, lifetime == identity, self.rowID == rowID,
                              height.isFinite, height > 0 else { return }
                        // Local state (for example, an oversight error) can change independently
                        // of the parent render key. Measure at the current width on the next layout.
                        (superview as? AppKitSidebarDocumentView)?.contentHeightChanged(
                            for: self, height: max(16, height.rounded(.up))
                        )
                    }
            )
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
        contentRevision = nil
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

    private var mountedCellsByRowID: [AppKitSidebarRowID: any AppKitSidebarCellView] = [:]
    private var cellPools: [AppKitSidebarCellKind: [any AppKitSidebarCellView]] = [:]
    private var isReconciling = false
    private var contentRevision: UInt64 = 0
    private(set) var needsReconcileAfterLayout = false

    var mountedRowCount: Int {
        mountedCellsByRowID.count
    }

    var mountedNativeRowCount: Int {
        mountedCellsByRowID.values.count { $0.cellKind != .hosted }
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
        contentRevision &+= 1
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
        reconcileVisibleCells(in: visibleRect, viewportWidth: viewportWidth, rebuild: true)
        return workspaceChanged
    }

    func reconcileForViewportChange(visibleRect: CGRect, viewportWidth: CGFloat) {
        // Resizing the document can synchronously clamp the clip view. The outer pass
        // reads the resulting bounds after every resize.
        guard !isReconciling else { return }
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
        let bottom = rowFrames.last.map { $0.y + $0.height } ?? 0
        let rebuild = needsReconcileAfterLayout || widthChanged
            || abs(frame.height - max(bottom, visibleRect.height)) >= 0.5
        needsReconcileAfterLayout = false
        reconcileVisibleCells(in: visibleRect, viewportWidth: viewportWidth, rebuild: rebuild)
    }

    fileprivate func contentHeightChanged(for cell: AppKitSidebarRowCellView, height: CGFloat) {
        guard let id = cell.rowID, mountedCellsByRowID[id] === cell,
              let measured = measuredHeightsByRowID[id], abs(measured - height) >= 0.5 else { return }
        measuredHeightsByRowID[id] = nil
        requestLayout()
    }

    private func requestLayout() {
        needsReconcileAfterLayout = true
        enclosingScrollView?.needsLayout = true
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
        let minY = max(0, visibleRect.minY - Self.viewportOverscan)
        let maxY = visibleRect.maxY + Self.viewportOverscan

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

    private func reconcileVisibleCells(in visibleRect: CGRect, viewportWidth: CGFloat, rebuild: Bool) {
        guard !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }

        guard let buildCell else { return }
        let contentWidth = max(1, viewportWidth - horizontalPadding * 2)
        var appearanceDrifted = false

        func currentRange() -> Range<Int> {
            visibleIndexRange(in: enclosingScrollView?.contentView.bounds ?? visibleRect)
        }
        if rebuild {
            rebuildLayoutFrames(viewportWidth: viewportWidth)
        }
        // Keep synchronous measurement bounded. A large correction can expose more rows
        // or clamp the scroll position after either pass.
        for pass in 0 ..< 2 {
            let range = currentRange()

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
                let wasMounted = mountedCellsByRowID[rowID] != nil
                var cell = mountedCellsByRowID[rowID]

                // Scrolling does not change a mounted row's model. Resolve oversight only
                // for new rows or a new presentation, including during a measurement pass.
                var contentChanged = false
                if cell == nil || cell?.contentRevision != contentRevision {
                    let built = buildCell(descriptor, contentWidth)
                    let desiredKind = built.content.cellKind
                    let resolvedCell: any AppKitSidebarCellView
                    if let existing = cell, existing.cellKind == desiredKind {
                        resolvedCell = existing
                    } else {
                        if let stale = cell {
                            if let occurrenceID = stale.activeOccurrenceID {
                                onActiveRowDisappeared?(occurrenceID)
                            }
                            stale.removeFromSuperview()
                            recycle(stale)
                        }
                        resolvedCell = dequeueCell(kind: desiredKind)
                        mountedCellsByRowID[rowID] = resolvedCell
                        addSubview(resolvedCell)
                    }
                    cell = resolvedCell
                    contentChanged = resolvedCell.configure(
                        rowID: rowID,
                        width: contentWidth,
                        renderKey: built.renderKey,
                        content: built.content
                    )
                    resolvedCell.contentRevision = contentRevision
                    if contentChanged {
                        cellsNeedingLayout.insert(rowID)
                    }
                    resolvedCell.activeOccurrenceID = built.activeAppearance?.occurrenceID
                    if !wasMounted, let appearance = built.activeAppearance,
                       onActiveRowAppeared?(appearance.occurrenceID, appearance.session, appearance.renderedFacts) == true
                    {
                        appearanceDrifted = true
                    }
                }

                guard let cell else { continue }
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

            if currentRange() == range { break }
            if pass == 1 { requestLayout() }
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

    private func dequeueCell(kind: AppKitSidebarCellKind) -> any AppKitSidebarCellView {
        if let recycled = cellPools[kind]?.popLast() {
            return recycled
        }
        switch kind {
        case .hosted:
            return AppKitSidebarRowCellView()
        case .dateHeader:
            return AppKitSidebarDateHeaderCellView()
        case .message:
            return AppKitSidebarMessageCellView()
        case .archivedRow:
            return AppKitSidebarArchivedRowCellView()
        }
    }

    private func recycle(_ cell: any AppKitSidebarCellView) {
        cell.resetForReuse()
        var pool = cellPools[cell.cellKind] ?? []
        if pool.count < Self.maxPooledCells {
            pool.append(cell)
            cellPools[cell.cellKind] = pool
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
        // The clip view can still publish bounds changes while AppKit retains a removed sidebar.
        let document = scrollView.sidebarDocumentView
        document.buildCell = nil
        document.unmountAllCells()
        document.onActiveRowAppeared = nil
        document.onActiveRowDisappeared = nil
        document.onAppearanceDriftDetected = nil
    }

    private func wireCallbacks(on scrollView: AppKitSidebarScrollView) {
        scrollView.sidebarDocumentView.buildCell = buildCell
        scrollView.sidebarDocumentView.onActiveRowAppeared = onActiveRowAppeared
        scrollView.sidebarDocumentView.onActiveRowDisappeared = onActiveRowDisappeared
        scrollView.sidebarDocumentView.onAppearanceDriftDetected = onAppearanceDriftDetected
    }
}
