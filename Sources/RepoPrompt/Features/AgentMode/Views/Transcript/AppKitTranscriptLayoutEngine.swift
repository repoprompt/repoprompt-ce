import CoreGraphics
import Foundation

/// Stable identity for every virtualized row hosted inside `AppKitTranscriptDocumentView`.
enum AppKitTranscriptRowID: Hashable {
    case historyBanner
    case historyStartDivider
    case entry(AgentTranscriptRenderEntries.Entry.ID)
    case runningIndicator
    case runFallback(String)
    case delegationApproval
    case interactionCard(String)
    case pendingSubmission(UUID)
}

/// Lightweight value descriptor for a single virtualized transcript row.
struct AppKitTranscriptRowDescriptor: Equatable {
    let id: AppKitTranscriptRowID
    let blockID: String?
    let topSpacing: CGFloat
    let estimatedHeight: CGFloat
}

/// Layout constants shared by the AppKit transcript document and floating navigation rail.
enum AppKitTranscriptLayoutMetrics {
    static let leadingInset: CGFloat = 16
    /// Constant trailing gutter wide enough for the 28pt navigation rail (at trailing 10pt)
    /// plus the macOS overlay scrollbar so floating controls never overlap bubbles or buttons.
    static let trailingGutter: CGFloat = 52
    static let topInset: CGFloat = 16
    static let overscanPadding: CGFloat = 220
    static let repinBottomThreshold: CGFloat = 16
    static let scrollToTopVisibilityThreshold: CGFloat = 120
    static let topAutoLoadTriggerY: CGFloat = 120
    static let topAutoLoadRearmY: CGFloat = 220
    static let heightChangeEpsilon: CGFloat = 0.5
    static let minimumRowHeight: CGFloat = 1
    static let widthInvalidationEpsilon: CGFloat = 0.5
    static let maxLiveTabsInMemory = 6
    static let maxSavedTabStates = 24
}

/// Pure, deterministic follow/detach state machine for the AppKit transcript scroll view.
///
/// Unlike the legacy SwiftUI heuristic engine, upward user intent ALWAYS detaches immediately
/// with zero suppression windows and never snaps back down when scrolling ends.
struct AppKitTranscriptScrollFollowState: Equatable {
    private(set) var isFollowingLiveBottom = true
    private(set) var isArmedForTopAutoLoad = true

    mutating func pinToLiveBottom() {
        isFollowingLiveBottom = true
    }

    mutating func detachFromLiveBottom() {
        isFollowingLiveBottom = false
    }

    mutating func reset(isFollowingLiveBottom: Bool = true) {
        self.isFollowingLiveBottom = isFollowingLiveBottom
        isArmedForTopAutoLoad = true
    }

    /// Processes a user-initiated scroll delta or bounds change.
    /// - Parameters:
    ///   - oldOriginY: Previous `clipView.bounds.origin.y`.
    ///   - newOriginY: Current `clipView.bounds.origin.y`.
    ///   - wheelDeltaY: Optional `NSEvent.scrollingDeltaY` (`> 0` scrolls toward top/history, `< 0` toward bottom).
    ///   - contentHeight: Current document height.
    ///   - viewportHeight: Current clip-view height.
    mutating func noteUserScroll(
        oldOriginY: CGFloat,
        newOriginY: CGFloat,
        wheelDeltaY: CGFloat? = nil,
        contentHeight: CGFloat,
        viewportHeight: CGFloat
    ) {
        let movedUp = newOriginY < oldOriginY - 0.5
        let movedDown = newOriginY > oldOriginY + 0.5
        let wheelUp = (wheelDeltaY ?? 0) > 0.1
        let wheelDown = (wheelDeltaY ?? 0) < -0.1

        if movedUp || (wheelUp && !movedDown) {
            isFollowingLiveBottom = false
            return
        }

        if movedDown || wheelDown {
            let maxScrollY = max(0, contentHeight - viewportHeight)
            let distanceToBottom = max(0, maxScrollY - newOriginY)
            if distanceToBottom <= AppKitTranscriptLayoutMetrics.repinBottomThreshold {
                isFollowingLiveBottom = true
            }
        }
    }

    /// Evaluates whether scrolling near the top should trigger automatic older-history reveal.
    mutating func evaluateTopAutoLoad(
        visibleMinY: CGFloat,
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        hasLoadableOlderHistory: Bool,
        isScrollingTowardHistory: Bool
    ) -> Bool {
        guard viewportHeight > 0, contentHeight > viewportHeight + 40 else {
            return false
        }
        if visibleMinY > AppKitTranscriptLayoutMetrics.topAutoLoadRearmY {
            isArmedForTopAutoLoad = true
            return false
        }
        guard visibleMinY <= AppKitTranscriptLayoutMetrics.topAutoLoadTriggerY,
              isArmedForTopAutoLoad,
              hasLoadableOlderHistory,
              isScrollingTowardHistory
        else {
            return false
        }
        isArmedForTopAutoLoad = false
        return true
    }
}

/// Pure virtualized layout and height-cache engine for `AppKitTranscriptDocumentView`.
///
/// Uses fixed per-kind estimates for offscreen rows (never volatile averages) and exact cached
/// heights for measured rows. Whenever rows above the viewport change height or are prepended,
/// computes the exact synchronous `visibleMinY` compensation so visible content stays pixel-locked.
struct AppKitTranscriptLayoutEngine {
    struct Anchor: Equatable {
        let rowID: AppKitTranscriptRowID
        let offsetFromViewportTop: CGFloat
    }

    private(set) var descriptors: [AppKitTranscriptRowDescriptor] = []
    private(set) var heightCache: [AppKitTranscriptRowID: CGFloat] = [:]
    private(set) var rowOrigins: [CGFloat] = []
    private(set) var rowHeights: [CGFloat] = []
    private(set) var rowIndexByID: [AppKitTranscriptRowID: Int] = [:]
    private(set) var firstRowIndexByBlockID: [String: Int] = [:]
    private(set) var bottomClearance: CGFloat = 0
    private(set) var totalContentHeight: CGFloat = 0
    private(set) var measuredWidth: CGFloat = 0

    init(
        heightCache: [AppKitTranscriptRowID: CGFloat] = [:],
        measuredWidth: CGFloat = 0
    ) {
        self.heightCache = heightCache
        self.measuredWidth = measuredWidth
    }

    func maxScrollY(viewportHeight: CGFloat) -> CGFloat {
        max(0, totalContentHeight - max(0, viewportHeight))
    }

    func distanceToBottom(visibleMinY: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        max(0, maxScrollY(viewportHeight: viewportHeight) - visibleMinY)
    }

    func cachedHeight(for id: AppKitTranscriptRowID) -> CGFloat? {
        heightCache[id]
    }

    func rowFrameY(at index: Int) -> (originY: CGFloat, height: CGFloat)? {
        guard rowOrigins.indices.contains(index), rowHeights.indices.contains(index) else { return nil }
        return (rowOrigins[index], rowHeights[index])
    }

    /// Finds the first row intersecting or below `visibleMinY` to serve as a pixel-stable anchor.
    func firstVisibleAnchor(visibleMinY: CGFloat) -> Anchor? {
        guard !descriptors.isEmpty else { return nil }
        let idx = firstRowIndex(withBottomGreaterThan: visibleMinY)
        guard descriptors.indices.contains(idx) else { return nil }
        return Anchor(
            rowID: descriptors[idx].id,
            offsetFromViewportTop: rowOrigins[idx] - visibleMinY
        )
    }

    /// Banners disappear during expansion and a collapsed range may be replaced.
    /// Only consider visible message rows, in reading order, as replacement anchors.
    func visibleContentAnchors(visibleMinY: CGFloat, viewportHeight: CGFloat) -> [Anchor] {
        visibleIndexRange(visibleMinY: visibleMinY, viewportHeight: viewportHeight, overscan: 0).compactMap { index in
            let id = descriptors[index].id
            guard case .entry = id else { return nil }
            return Anchor(rowID: id, offsetFromViewportTop: rowOrigins[index] - visibleMinY)
        }
    }

    /// Replaces the row list / clearance / width and returns the anchor-compensated `visibleMinY`.
    @discardableResult
    mutating func updateRows(
        _ newDescriptors: [AppKitTranscriptRowDescriptor],
        bottomClearance newBottomClearance: CGFloat,
        contentWidth: CGFloat,
        viewportHeight: CGFloat,
        currentVisibleMinY: CGFloat,
        isFollowingLiveBottom: Bool
    ) -> CGFloat {
        let anchor = isFollowingLiveBottom ? nil : firstVisibleAnchor(visibleMinY: currentVisibleMinY)

        if contentWidth > 0,
           measuredWidth > 0,
           abs(contentWidth - measuredWidth) >= AppKitTranscriptLayoutMetrics.widthInvalidationEpsilon
        {
            heightCache.removeAll(keepingCapacity: true)
        }
        // Keep the width of the actual measurement across subpixel frame changes.
        if contentWidth > 0, measuredWidth == 0 || abs(contentWidth - measuredWidth) >= AppKitTranscriptLayoutMetrics.widthInvalidationEpsilon {
            measuredWidth = contentWidth
        }

        // Prune stale cache entries only when the cache grows large relative to active rows,
        // keeping transient updates O(N) without thrashing.
        if heightCache.count > max(newDescriptors.count * 2, 256) {
            let validIDs = Set(newDescriptors.map(\.id))
            heightCache = heightCache.filter { validIDs.contains($0.key) }
        }

        descriptors = newDescriptors
        bottomClearance = max(0, newBottomClearance)
        rebuildGeometry()

        return resolvedVisibleMinY(
            anchor: anchor,
            fallbackVisibleMinY: currentVisibleMinY,
            viewportHeight: viewportHeight,
            isFollowingLiveBottom: isFollowingLiveBottom
        )
    }

    static func minimumHeight(for id: AppKitTranscriptRowID) -> CGFloat {
        id == .delegationApproval ? 0 : AppKitTranscriptLayoutMetrics.minimumRowHeight
    }

    /// Records a newly measured exact height for `id` and returns whether geometry changed along
    /// with the exact synchronously compensated `visibleMinY`.
    mutating func recordMeasuredHeight(
        _ measuredHeight: CGFloat,
        for id: AppKitTranscriptRowID,
        viewportHeight: CGFloat,
        currentVisibleMinY: CGFloat,
        isFollowingLiveBottom: Bool
    ) -> (didChange: Bool, adjustedVisibleMinY: CGFloat) {
        let clamped = max(Self.minimumHeight(for: id), measuredHeight.rounded(.up))
        guard let index = rowIndexByID[id] else {
            return (false, currentVisibleMinY)
        }
        let previousHeight = rowHeights[index]
        let previousCached = heightCache[id]
        if previousCached != nil, abs(clamped - previousHeight) <= AppKitTranscriptLayoutMetrics.heightChangeEpsilon {
            return (false, currentVisibleMinY)
        }
        let delta = clamped - previousHeight
        heightCache[id] = clamped
        guard abs(delta) > AppKitTranscriptLayoutMetrics.heightChangeEpsilon else {
            return (false, currentVisibleMinY)
        }

        let rowOriginY = rowOrigins[index]
        let previousRowBottomY = rowOriginY + previousHeight
        rowHeights[index] = clamped
        if index + 1 < rowOrigins.count {
            for i in (index + 1) ..< rowOrigins.count {
                rowOrigins[i] += delta
            }
        }
        totalContentHeight += delta

        if isFollowingLiveBottom {
            return (true, maxScrollY(viewportHeight: viewportHeight))
        }

        // Only shift the viewport origin by `delta` when the resized row ended strictly above
        // the viewport top. If the row straddles the viewport top, the user is reading inside
        // it, so growing below the reading line must not jump the viewport.
        let adjustedY: CGFloat = if previousRowBottomY <= currentVisibleMinY + 0.5 {
            max(0, min(maxScrollY(viewportHeight: viewportHeight), currentVisibleMinY + delta))
        } else {
            max(0, min(maxScrollY(viewportHeight: viewportHeight), currentVisibleMinY))
        }
        return (true, adjustedY)
    }

    /// O(log N) binary search for the visible + overscan row index range.
    func visibleIndexRange(
        visibleMinY: CGFloat,
        viewportHeight: CGFloat,
        overscan: CGFloat = AppKitTranscriptLayoutMetrics.overscanPadding
    ) -> Range<Int> {
        guard !descriptors.isEmpty, viewportHeight > 0 else { return 0 ..< 0 }
        let minY = max(0, visibleMinY - overscan)
        let maxY = visibleMinY + viewportHeight + overscan
        let lower = firstRowIndex(withBottomGreaterThan: minY)
        guard lower < descriptors.count else { return descriptors.count ..< descriptors.count }
        let upper = firstRowIndex(withOriginGreaterThan: maxY, startingAt: lower)
        return lower ..< upper
    }

    /// Computes the exact scroll offset to bring `blockID` into view even when offscreen.
    func scrollOffsetForBlock(
        id blockID: String,
        placement: TranscriptScrollBlockPlacement,
        viewportHeight: CGFloat
    ) -> CGFloat? {
        guard let index = firstRowIndexByBlockID[blockID],
              rowOrigins.indices.contains(index),
              rowHeights.indices.contains(index)
        else { return nil }
        let originY = rowOrigins[index]
        let height = rowHeights[index]
        let desiredY: CGFloat = switch placement {
        case .top:
            max(0, originY - AppKitTranscriptLayoutMetrics.topInset)
        case .center:
            max(0, originY - max(0, (viewportHeight - height) * 0.5))
        }
        return min(maxScrollY(viewportHeight: viewportHeight), desiredY)
    }

    /// Finds the index of the navigable response block currently nearest the viewport top.
    func currentResponseIndex(
        for responseBlockIDs: [String],
        visibleMinY: CGFloat,
        viewportHeight: CGFloat,
        isNearBottom: Bool
    ) -> Int {
        guard !responseBlockIDs.isEmpty else { return 0 }
        if isNearBottom {
            return responseBlockIDs.count - 1
        }
        let probeY = visibleMinY + min(64, viewportHeight * 0.2)
        var bestIndex = 0
        for (idx, blockID) in responseBlockIDs.enumerated() {
            guard let rowIndex = firstRowIndexByBlockID[blockID],
                  rowOrigins.indices.contains(rowIndex)
            else { continue }
            if rowOrigins[rowIndex] <= probeY + 2 {
                bestIndex = idx
            } else {
                break
            }
        }
        return bestIndex
    }

    /// Resolves the previous response block that actually moves the viewport upward from
    /// `visibleMinY`, skipping trailing responses whose clamped `.top` offset already sits
    /// at or below `visibleMinY` (which previously caused ▲ at the bottom to no-op).
    func previousResponseTargetIndex(
        for responseBlockIDs: [String],
        visibleMinY: CGFloat,
        viewportHeight: CGFloat,
        isNearBottom: Bool
    ) -> Int? {
        guard !responseBlockIDs.isEmpty else { return nil }
        let current = currentResponseIndex(
            for: responseBlockIDs,
            visibleMinY: visibleMinY,
            viewportHeight: viewportHeight,
            isNearBottom: isNearBottom
        )
        var candidate = min(current - 1, responseBlockIDs.count - 1)
        while candidate >= 0 {
            if let offset = scrollOffsetForBlock(
                id: responseBlockIDs[candidate],
                placement: .top,
                viewportHeight: viewportHeight
            ), offset < visibleMinY - 2 {
                return candidate
            }
            candidate -= 1
        }
        return nil
    }

    /// Resolves the next response block that actually moves the viewport downward from
    /// `visibleMinY`, returning `nil` when scrolling to the bottom is the only remaining move.
    func nextResponseTargetIndex(
        for responseBlockIDs: [String],
        visibleMinY: CGFloat,
        viewportHeight: CGFloat,
        isNearBottom: Bool
    ) -> Int? {
        guard !responseBlockIDs.isEmpty, !isNearBottom else { return nil }
        let current = currentResponseIndex(
            for: responseBlockIDs,
            visibleMinY: visibleMinY,
            viewportHeight: viewportHeight,
            isNearBottom: false
        )
        var candidate = current + 1
        while candidate < responseBlockIDs.count {
            if let offset = scrollOffsetForBlock(
                id: responseBlockIDs[candidate],
                placement: .top,
                viewportHeight: viewportHeight
            ), offset > visibleMinY + 2 {
                return candidate
            }
            candidate += 1
        }
        return nil
    }

    // MARK: - Internals

    private mutating func rebuildGeometry() {
        let count = descriptors.count
        rowOrigins.removeAll(keepingCapacity: true)
        rowHeights.removeAll(keepingCapacity: true)
        rowIndexByID.removeAll(keepingCapacity: true)
        firstRowIndexByBlockID.removeAll(keepingCapacity: true)
        rowOrigins.reserveCapacity(count)
        rowHeights.reserveCapacity(count)
        rowIndexByID.reserveCapacity(count)

        var y = AppKitTranscriptLayoutMetrics.topInset
        for (index, descriptor) in descriptors.enumerated() {
            if index > 0 {
                y += descriptor.topSpacing
            }
            let height = heightCache[descriptor.id] ?? max(Self.minimumHeight(for: descriptor.id), descriptor.estimatedHeight)
            rowOrigins.append(y)
            rowHeights.append(height)
            rowIndexByID[descriptor.id] = index
            if let blockID = descriptor.blockID, firstRowIndexByBlockID[blockID] == nil {
                firstRowIndexByBlockID[blockID] = index
            }
            y += height
        }
        totalContentHeight = y + bottomClearance
    }

    func resolvedVisibleMinY(
        anchor: Anchor?,
        fallbackVisibleMinY: CGFloat,
        viewportHeight: CGFloat,
        isFollowingLiveBottom: Bool
    ) -> CGFloat {
        let maxY = maxScrollY(viewportHeight: viewportHeight)
        if isFollowingLiveBottom {
            return maxY
        }
        if let anchor, let newIndex = rowIndexByID[anchor.rowID], rowOrigins.indices.contains(newIndex) {
            let target = rowOrigins[newIndex] - anchor.offsetFromViewportTop
            return max(0, min(maxY, target))
        }
        return max(0, min(maxY, fallbackVisibleMinY))
    }

    private func firstRowIndex(withBottomGreaterThan targetY: CGFloat) -> Int {
        var low = 0
        var high = descriptors.count
        while low < high {
            let mid = (low + high) / 2
            if rowOrigins[mid] + rowHeights[mid] <= targetY {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private func firstRowIndex(withOriginGreaterThan targetY: CGFloat, startingAt start: Int) -> Int {
        var low = start
        var high = descriptors.count
        while low < high {
            let mid = (low + high) / 2
            if rowOrigins[mid] <= targetY {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}
