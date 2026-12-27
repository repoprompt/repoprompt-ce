import Foundation
import os

/// The canonical user-visible conversation for one live endpoint, plus the metadata the sanitizer
/// and read cursors need.
///
/// This is deliberately **not** the target window's presentation state: `visibleRows`, reveal
/// toggles, collapse degradation, and the window-local presentation revision all change for
/// display-only reasons and would make an observer's history depend on what the target's user
/// happened to have expanded.
package struct AgentSessionLinkCanonicalTranscript: Equatable {
    /// Archived + working projection rows in stable `(sequenceIndex, timestamp)` order.
    package let rows: [AgentChatItem]
    /// Rows whose owning render block is a compacted-summary block.
    package let summaryRowIDs: Set<UUID>
    /// Non-authoritative diagnostic hint only. It never determines cursor validity: anchor existence
    /// does.
    package let sourceItemsRevision: UInt64?

    package init(
        rows: [AgentChatItem],
        summaryRowIDs: Set<UUID>,
        sourceItemsRevision: UInt64?
    ) {
        self.rows = rows
        self.summaryRowIDs = summaryRowIDs
        self.sourceItemsRevision = sourceItemsRevision
    }

    #if DEBUG
        private nonisolated static let canonicalBuildObserver = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(
            initialState: nil
        )

        package nonisolated static func test_setCanonicalBuildObserver(_ observer: (@Sendable () -> Void)?) {
            canonicalBuildObserver.withLock { $0 = observer }
        }
    #endif

    /// Pure canonical projection: runtime tool-result policy, then the canonical archived + working
    /// projection builder.
    package nonisolated static func make(
        from transcript: AgentTranscript,
        sourceItemsRevision: UInt64?
    ) -> AgentSessionLinkCanonicalTranscript {
        #if DEBUG
            canonicalBuildObserver.withLock { $0 }?()
        #endif
        // `runtimeTranscript` applies the shared tool-result policy and returns the projection it
        // stabilized against, so the rows below match the policy-sanitized transcript exactly. The
        // oversight-only sanitizer then applies its stricter final layer on top of every row.
        let materialized = AgentTranscriptPolicyPipeline.runtimeTranscript(transcript)
        let projection = materialized.projection
        let rows = (projection.archivedRows + projection.workingRows).sorted { lhs, rhs in
            if lhs.sequenceIndex == rhs.sequenceIndex {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.sequenceIndex < rhs.sequenceIndex
        }
        var summaryRowIDs: Set<UUID> = []
        for block in projection.archivedBlocks + projection.workingBlocks
            where AgentSessionLinkTranscriptSanitizer.summaryBlockKinds.contains(block.kind)
        {
            summaryRowIDs.formUnion(block.rows.map(\.id))
        }
        return AgentSessionLinkCanonicalTranscript(
            rows: rows,
            summaryRowIDs: summaryRowIDs,
            sourceItemsRevision: sourceItemsRevision
        )
    }
}

/// Why an overseen transcript could not be read right now.
package enum AgentSessionLinkReadUnavailableReason: String, Error, Equatable {
    /// Retryable: the target has not finished hydrating its persisted state.
    case targetLoading = "target_loading"
    /// The exact endpoint incarnation is gone.
    case endpointInvalidated = "endpoint_invalidated"
}
