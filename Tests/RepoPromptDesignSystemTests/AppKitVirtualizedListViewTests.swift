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

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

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
        scrollView.scrollToBottom(animated: false)
        XCTAssertGreaterThan(document.mountedRowCount, 0)
        XCTAssertLessThan(document.mountedRowCount, 40)
        XCTAssertNotNil(bodyBuildCountsByID[119], "Scrolling to bottom must materialize the final row")
    }

    private func findView<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for subview in root.subviews {
            if let match = findView(ofType: type, in: subview) { return match }
        }
        return nil
    }
}
