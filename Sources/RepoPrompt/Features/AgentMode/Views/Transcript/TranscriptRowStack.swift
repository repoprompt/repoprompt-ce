import SwiftUI

/// Stacks transcript rows, choosing between exact and estimated layout by row count.
///
/// `LazyVStack` estimates the height of rows it has not built from the average of those it has.
/// Transcripts mix 50-point tool cards with messages thousands of points tall, so scrolling swings
/// that average by thousands of points. The new total moves the visible range, which places
/// different rows, which changes the average again. SwiftUI can repeat this forever inside a single
/// run-loop turn, which hangs the app (issue #2105). Making the rows cheaper does not prevent it.
///
/// A plain stack measures a short transcript exactly. Choose once per mounted window:
/// replacing the stack while a reply streams would discard selection and row-local state.
/// If a short window grows, keep its existing rows in place and only defer the overflow.
/// A long history starts fully lazy so first reveal does not build an offscreen prefix.
struct TranscriptRowStack<Row: Identifiable, Content: View>: View {
    private let rows: [Row]
    private let spacing: CGFloat
    private let content: (Row) -> Content
    @State private var exactWindow: ExactWindow?

    /// Keep a reference to a row away from both the changing tail and the
    /// collapsed-history header. Loading older turns can prepend rows; it
    /// should not replace the already mounted controls or selected text.
    private struct ExactWindow {
        let middle: Row.ID?
        let offset: Int

        init?(_ rows: [Row]) {
            guard TranscriptRowStackPolicy.usesExactLayout(rowCount: rows.count) else { return nil }
            offset = rows.count / 2
            middle = rows.isEmpty ? nil : rows[offset].id
        }

        func range(in rows: [Row]) -> Range<Int> {
            let limit = TranscriptRowStackPolicy.exactLayoutRowLimit
            guard rows.count > limit else { return rows.indices }
            // Ordinary appends keep the same prefix and require no search.
            guard let middle, rows[offset].id != middle,
                  let moved = rows.lastIndex(where: { $0.id == middle }) else { return 0 ..< limit }
            let lower = min(rows.count - limit, max(0, moved - offset))
            return lower ..< lower + limit
        }
    }

    init(rows: [Row], spacing: CGFloat, @ViewBuilder content: @escaping (Row) -> Content) {
        self.rows = rows
        self.spacing = spacing
        self.content = content
        _exactWindow = State(initialValue: ExactWindow(rows))
    }

    var body: some View {
        if let exactWindow {
            let range = exactWindow.range(in: rows)
            VStack(alignment: .leading, spacing: spacing) {
                if range.lowerBound > 0 {
                    LazyVStack(alignment: .leading, spacing: spacing) {
                        ForEach(rows[..<range.lowerBound], content: content)
                    }
                }
                ForEach(rows[range], content: content)
                if range.upperBound < rows.endIndex {
                    LazyVStack(alignment: .leading, spacing: spacing) {
                        ForEach(rows[range.upperBound...], content: content)
                    }
                }
            }
        } else {
            LazyVStack(alignment: .leading, spacing: spacing) {
                ForEach(rows, content: content)
            }
        }
    }
}

enum TranscriptRowStackPolicy {
    /// Exact layout costs about 3 ms per row in a debug build, so this bounds the added mount time
    /// to a fraction of a second.
    static let exactLayoutRowLimit = 120

    static func usesExactLayout(rowCount: Int) -> Bool {
        rowCount <= exactLayoutRowLimit
    }
}
