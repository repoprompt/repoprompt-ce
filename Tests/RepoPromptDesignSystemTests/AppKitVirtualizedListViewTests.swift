import AppKit
@testable import RepoPromptDesignSystem
import SwiftUI
import XCTest

@MainActor
final class AppKitVirtualizedListViewTests: XCTestCase {
    func testMountsBoundedViewportSliceRecyclesOnScrollAndSkipsUnchangedRenderKeys() throws {
        var bodyBuildCountsByID: [Int: Int] = [:]
        let rows = (0 ..< 120).map { index in
            AppKitVirtualizedListRow(id: index, renderKey: "Row \(index)", estimatedHeight: 36)
        }

        let view = AppKitVirtualizedListView(
            resetToken: "session-1",
            rows: rows,
            contentInsets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8),
            rowSpacing: 4
        ) { id, key in
            bodyBuildCountsByID[id, default: 0] += 1
            return AnyView(
                Text(key)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            )
        }

        let host = NSHostingView(rootView: view)
        let window = makeWindow(host)
        defer { window.close() }

        let scrollView = try XCTUnwrap(
            findView(ofType: AppKitVirtualizedListScrollView<Int, String>.self, in: host)
        )
        let document = scrollView.listDocumentView

        XCTAssertEqual(document.totalRowCount, 120)
        XCTAssertGreaterThan(document.mountedRowCount, 0)
        XCTAssertLessThan(
            document.mountedRowCount, 40,
            "Virtualized list must mount only visible rows plus overscan"
        )

        // Updating a single visible row's renderKey must rebuild ONLY that row.
        bodyBuildCountsByID.removeAll()
        var updatedRows = rows
        updatedRows[0] = AppKitVirtualizedListRow(id: 0, renderKey: "Row 0 updated", estimatedHeight: 36)
        host.rootView = AppKitVirtualizedListView(
            resetToken: "session-1",
            rows: updatedRows,
            contentInsets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8),
            rowSpacing: 4
        ) { id, key in
            bodyBuildCountsByID[id, default: 0] += 1
            return AnyView(
                Text(key)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            )
        }
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            Set(bodyBuildCountsByID.keys), [0],
            "Unchanged visible rows must skip SwiftUI rootView updates completely"
        )

        // Scrolling to the bottom keeps mounted cell count bounded and materializes tail rows.
        bodyBuildCountsByID.removeAll()
        scrollView.scrollToBottom()
        XCTAssertGreaterThan(document.mountedRowCount, 0)
        XCTAssertLessThan(document.mountedRowCount, 40)
        XCTAssertNotNil(bodyBuildCountsByID[119], "Scrolling to bottom must materialize the final row")
    }

    func testLargeEstimatesFillTheViewportAndAFilteredListUsesTheClampedOrigin() async throws {
        let settled = expectation(description: "Overestimated rows filled the visible viewport")
        var published = false
        func makeList(_ count: Int) -> AppKitVirtualizedListView<Int, Int> {
            AppKitVirtualizedListView(
                resetToken: "files",
                rows: (0 ..< count).map { AppKitVirtualizedListRow(id: $0, renderKey: $0, estimatedHeight: 160) },
                rowSpacing: 0,
                onScrollGeometryChanged: { _, _ in
                    if !published {
                        published = true
                        settled.fulfill()
                    }
                }
            ) { _, _ in AnyView(Color.blue.frame(height: 16)) }
        }
        let host = NSHostingView(rootView: makeList(120))
        let window = makeWindow(host)
        defer { window.close() }
        let scroll = try XCTUnwrap(findView(ofType: AppKitVirtualizedListScrollView<Int, Int>.self, in: host))
        let document = scroll.listDocumentView
        XCTAssertFalse(published, "Geometry cannot synchronously change state during updateNSView")
        await fulfillment(of: [settled], timeout: 5)
        let frames = document.subviews.map(\.frame).sorted { $0.minY < $1.minY }
        XCTAssertEqual(try XCTUnwrap(frames.first).minY, 0, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(frames.last).maxY, scroll.contentView.bounds.maxY)
        XCTAssertLessThan(frames.count, 40)
        for (previous, next) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(previous.maxY, next.minY, accuracy: 0.5)
        }

        scroll.scrollToBottom()
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        host.rootView = makeList(2)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 0.5)
        XCTAssertEqual(document.mountedRowCount, 2)

        AppKitVirtualizedListView<Int, Int>.dismantleNSView(scroll, coordinator: ())
        scroll.reconcileViewport()
        XCTAssertEqual(document.mountedRowCount, 0)
        XCTAssertNil(document.buildView)
        XCTAssertNil(document.onScrollGeometryChanged)
    }

    func testReadingAnchorSurvivesPrependingRowsAndPinFollowsResizeUntilManualInput() throws {
        func conversation(first: Int, key: String, pinned: Bool) -> AppKitVirtualizedListView<Int, Int> {
            AppKitVirtualizedListView(
                resetToken: key,
                rows: (first ..< 120).map { AppKitVirtualizedListRow(id: $0, renderKey: $0, estimatedHeight: 40) },
                rowSpacing: 0,
                bottomPadding: 32,
                pinToBottom: pinned
            ) { _, _ in AnyView(Color.blue.frame(height: 40)) }
        }

        let host = NSHostingView(rootView: conversation(first: 20, key: "A", pinned: false))
        let window = makeWindow(host)
        defer { window.close() }
        let scroll = try XCTUnwrap(findView(ofType: AppKitVirtualizedListScrollView<Int, Int>.self, in: host))
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: 405))
        host.rootView = conversation(first: 0, key: "A", pinned: false)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, 1205, accuracy: 0.5, "Showing earlier messages must keep row 30 in place")
        host.rootView = conversation(first: 0, key: "B", pinned: false)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, 0, accuracy: 0.5)

        host.rootView = conversation(first: 0, key: "B", pinned: true)
        host.layoutSubtreeIfNeeded()
        let document = scroll.listDocumentView
        XCTAssertEqual(clip.bounds.maxY, document.bounds.maxY, accuracy: 0.5)
        window.setContentSize(NSSize(width: 360, height: 240))
        window.layoutIfNeeded()
        XCTAssertEqual(clip.bounds.height, 240, accuracy: 0.5)
        XCTAssertEqual(clip.bounds.maxY, document.bounds.maxY, accuracy: 0.5)

        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        clip.scroll(to: NSPoint(x: 0, y: 805))
        window.setContentSize(NSSize(width: 360, height: 300))
        window.layoutIfNeeded()
        XCTAssertEqual(clip.bounds.minY, 805, accuracy: 0.5)
    }

    func testShowingEarlierAnchorsTheFirstMessageBelowThePagingButton() throws {
        func content(first: Int) -> AppKitVirtualizedListView<Int, Int> {
            let header = AppKitVirtualizedListRow(id: -1, renderKey: -1, estimatedHeight: 40, anchorsReadingPosition: false)
            let rows = (first ..< 120).map { AppKitVirtualizedListRow(id: $0, renderKey: $0, estimatedHeight: 40) }
            return AppKitVirtualizedListView(
                resetToken: "conversation",
                rows: first == 0 ? rows : [header] + rows,
                rowSpacing: 0,
                scrollToBottomToken: 1
            ) { _, _ in AnyView(Color.blue.frame(height: 40)) }
        }
        let host = NSHostingView(rootView: content(first: 40))
        let window = makeWindow(host)
        defer { window.close() }
        let scroll = try XCTUnwrap(findView(ofType: AppKitVirtualizedListScrollView<Int, Int>.self, in: host))
        let clip = scroll.contentView
        XCTAssertEqual(clip.bounds.maxY, scroll.listDocumentView.bounds.maxY, accuracy: 0.5)
        clip.scroll(to: .zero)
        host.rootView = content(first: 20)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, 800, accuracy: 0.5)
        clip.scroll(to: NSPoint(x: 0, y: 10))
        host.rootView = content(first: 0)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, 770, accuracy: 0.5, "The paging button disappeared on the last page")
    }

    func testFontChangesInvalidateEqualKeysAndHeights() throws {
        var builds = 0
        func content(_ preset: FontScalePreset, visible: Bool = true, font: Font = .body) -> some View {
            AppKitVirtualizedListView(
                rows: [AppKitVirtualizedListRow(id: 1, renderKey: "file", estimatedHeight: 32)]
            ) { _, _ in
                builds += 1
                return AnyView(ScaledRow())
            }
            .environment(\.repoPromptFontScalePreset, preset)
            .environment(\.windowIsPresentationVisible, visible)
            .font(font)
        }
        let host = NSHostingView(rootView: content(.normal))
        let window = makeWindow(host)
        defer { window.close() }
        let scroll = try XCTUnwrap(findView(ofType: AppKitVirtualizedListScrollView<Int, String>.self, in: host))
        let initial = try XCTUnwrap(scroll.listDocumentView.subviews.first).frame.height
        builds = 0
        host.rootView = content(.extraLarge)
        host.layoutSubtreeIfNeeded()
        let updated = try XCTUnwrap(scroll.listDocumentView.subviews.first).frame.height
        XCTAssertGreaterThan(builds, 0)
        XCTAssertGreaterThan(updated, initial)
        host.rootView = content(.extraLarge, visible: false)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(try XCTUnwrap(scroll.listDocumentView.subviews.first).frame.height, 20, accuracy: 0.5)
        host.rootView = content(.extraLarge, visible: false, font: .title)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(try XCTUnwrap(scroll.listDocumentView.subviews.first).frame.height, 28, accuracy: 0.5)
    }

    private struct ScaledRow: View {
        @Environment(\.repoPromptFontScalePreset) private var preset
        @Environment(\.windowIsPresentationVisible) private var visible
        @Environment(\.font) private var font

        var body: some View {
            Color.blue.frame(height: visible ? preset.scaledMetric(42) : (font == .title ? 28 : 20))
        }
    }

    private func makeWindow(_ view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 320),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return window
    }

    private func findView<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = findView(ofType: type, in: subview) { return match }
        }
        return nil
    }
}
