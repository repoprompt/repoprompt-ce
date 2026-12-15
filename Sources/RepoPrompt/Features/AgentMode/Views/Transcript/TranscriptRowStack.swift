import SwiftUI

/// Stacks transcript rows, choosing between exact and estimated layout by row count.
///
/// `LazyVStack` estimates the height of rows it has not built from the average of those it has.
/// Transcripts mix 50-point tool cards with messages thousands of points tall, so scrolling swings
/// that average by thousands of points. The new total moves the visible range, which places
/// different rows, which changes the average again. SwiftUI can repeat this forever inside a single
/// run-loop turn, which hangs the app (issue #2105). Making the rows cheaper does not prevent it.
///
/// A plain `VStack` measures every row, so its height does not depend on the scroll position. The
/// compacted transcript window stays well under `exactLayoutRowLimit`. Longer windows, such as
/// history the user has fully expanded, stay lazy because building all of them would stall the reveal.
struct TranscriptRowStack<Content: View>: View {
    let rowCount: Int
    let spacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        if TranscriptRowStackPolicy.usesExactLayout(rowCount: rowCount) {
            VStack(alignment: .leading, spacing: spacing) { content }
        } else {
            LazyVStack(alignment: .leading, spacing: spacing) { content }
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
