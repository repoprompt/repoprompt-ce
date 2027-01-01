import CryptoKit
import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package enum AgentTranscriptReplyClassifier {
    package enum State {
        case inactive, awaitingReply, inReply

        package mutating func consume(_ activity: AgentTranscriptActivity) -> Bool {
            switch activity.itemKind {
            case .user:
                self = .awaitingReply
            case .assistant, .assistantInline:
                guard AgentDisplayableText.hasDisplayableBody(activity.text), self != .inactive else { return false }
                self = .inReply
                return true
            case .toolCall, .toolResult:
                if self == .inReply { self = .inactive }
            default:
                break
            }
            return false
        }
    }

    /// Classifies ordered activities without inferring intent from their text or length.
    package static func replyActivityIDs(in activities: [AgentTranscriptActivity], startsAfterUser: Bool = false) -> Set<UUID> {
        var state: State = startsAfterUser ? .awaitingReply : .inactive
        var ids = Set<UUID>()
        for activity in activities where state.consume(activity) {
            ids.insert(activity.id)
        }
        return ids
    }
}

/// Ordered ranges of hidden work and visible replies within a collapsible prefix.
/// Indices refer to the input leaves and preserve their original order.
package struct AgentTranscriptReplySplitPlan: Equatable {
    package enum Segment: Equatable {
        case group(Range<Int>)
        case reply(Int)
    }

    package let segments: [Segment]

    /// Shared by compacted block assembly and the count-only path for hidden writers.
    init?(compactLeafCount: Int, replyIndices: [Int], buckets: [Int], conclusionCuts: [Int]) {
        var breaks = buckets.indices.dropFirst().filter { buckets[$0 - 1] != buckets[$0] }
        breaks.append(contentsOf: conclusionCuts.filter { $0 > 0 && $0 < compactLeafCount })
        guard !replyIndices.isEmpty || !breaks.isEmpty else { return nil }
        self.init(leafCount: compactLeafCount, replyIndices: replyIndices, breakIndices: Array(Set(breaks)).sorted())
    }

    package init(replyFlags: [Bool]) {
        self.init(leafCount: replyFlags.count, replyIndices: replyFlags.indices.filter { replyFlags[$0] })
    }

    package init(leafCount: Int, replyIndices: [Int], breakIndices: [Int] = []) {
        var segments: [Segment] = []
        var runStart = 0
        var replyCursor = 0
        var breakCursor = 0
        while replyCursor < replyIndices.count || breakCursor < breakIndices.count {
            let reply = replyCursor < replyIndices.count ? replyIndices[replyCursor] : leafCount
            let boundary = breakCursor < breakIndices.count ? breakIndices[breakCursor] : leafCount
            let index = min(reply, boundary)
            guard index < leafCount else { break }
            if runStart < index { segments.append(.group(runStart ..< index)) }
            runStart = index
            if boundary == index { breakCursor += 1 }
            if reply == index {
                segments.append(.reply(index))
                runStart = index + 1
                replyCursor += 1
            }
        }
        if runStart < leafCount { segments.append(.group(runStart ..< leafCount)) }
        self.segments = segments
    }
}

package enum AgentTranscriptProjectionBuilder {
    static func debugRowSummary(_ item: AgentChatItem) -> String {
        let label = item.toolName ?? item.kind.rawValue
        return "\(item.sequenceIndex):\(item.kind.rawValue):\(label):stream=\(item.isStreaming)"
    }

    static func debugBlockSummary(_ block: AgentTranscriptRenderBlock) -> String {
        let rowSummary = block.rows.map { "\($0.sequenceIndex):\($0.kind.rawValue)" }.joined(separator: ",")
        return "\(block.kind.rawValue){\(rowSummary)}"
    }

    struct ReusableProjectionPrefix {
        let turnCount: Int
        let workingBlocks: [AgentTranscriptRenderBlock]
        let archivedBlocks: [AgentTranscriptRenderBlock]
        let workingRows: [AgentChatItem]
        let archivedRows: [AgentChatItem]
        let rowAnchorIndex: [UUID: AgentTranscriptAnchor]
        let anchorBlockIndex: [AgentTranscriptAnchor: String]
    }

    struct GroupedHistoryCollapsePlan {
        let contentBlocks: [AgentTranscriptRenderBlock]
        let conclusionBlocks: [AgentTranscriptRenderBlock]
        let collapsedPrefix: [AgentTranscriptRenderBlock]
        let groupedPrefix: [AgentTranscriptRenderBlock]
        let detailedSuffix: [AgentTranscriptRenderBlock]
        let bufferedLeadingAssistant: AgentTranscriptRenderBlock?
        let collapseDigest: String
    }

    struct AppendedProjectionState {
        let workingBlocks: [AgentTranscriptRenderBlock]
        let archivedBlocks: [AgentTranscriptRenderBlock]
        let workingRows: [AgentChatItem]
        let archivedRows: [AgentChatItem]
        let rowAnchorIndex: [UUID: AgentTranscriptAnchor]
        let anchorBlockIndex: [AgentTranscriptAnchor: String]
    }

    /// Refreshes completed full-turn grouped-history summary caches.
    /// Also intentionally tightens `frozenDetailedToolTailLimit` when an eligible completed
    /// full turn emits grouped history under the current newest-first allocation. Callers
    /// must use the returned transcript; this method is not cache-only.
    package static func refreshCompletedFullTurnGroupedHistoryCaches(
        in transcript: AgentTranscript,
        reusablePrefixTurnCount: Int? = nil,
        onSummaryRebuild: ((UUID) -> Void)? = nil
    ) -> AgentTranscript {
        var updatedTranscript = transcript
        let context = AgentTranscriptProjectionBuildContext()
        let firstTurnIndex = min(max(0, reusablePrefixTurnCount ?? 0), updatedTranscript.turns.count)
        let detailedToolTailLimits = detailedToolTailLimits(for: updatedTranscript)
        for turnIndex in updatedTranscript.turns.indices {
            let turn = updatedTranscript.turns[turnIndex]
            if turnIndex < firstTurnIndex, turn.retentionTier != .full {
                continue
            }
            let detailedToolTailLimit = detailedToolTailLimits[turn.id] ?? 0
            if turnIndex < firstTurnIndex,
               canReuseGroupedHistoryState(
                   for: turn,
                   detailedToolTailLimit: detailedToolTailLimit
               )
            {
                continue
            }
            let isEligible = turn.retentionTier == .full
                && turn.isCompleted
                && !turn.responseSpans.contains(where: { $0.lifecycle == .open })
            guard isEligible else {
                for spanIndex in updatedTranscript.turns[turnIndex].responseSpans.indices {
                    if updatedTranscript.turns[turnIndex].responseSpans[spanIndex].fullRenderGroupedHistoryCache != nil {
                        updatedTranscript.turns[turnIndex].responseSpans[spanIndex].fullRenderGroupedHistoryCache = nil
                    }
                }
                continue
            }
            var didCollapseTurn = false
            var emittedConclusionActivityIDs = Set<UUID>()
            for spanIndex in updatedTranscript.turns[turnIndex].responseSpans.indices {
                let span = updatedTranscript.turns[turnIndex].responseSpans[spanIndex]
                let leafBlocks = fullSpanLeafBlocks(
                    for: span,
                    in: turn,
                    archived: false,
                    context: context,
                    emittedConclusionActivityIDs: &emittedConclusionActivityIDs
                )
                guard let plan = groupedHistoryCollapsePlan(
                    in: leafBlocks,
                    spanID: span.id,
                    detailedToolTailLimit: detailedToolTailLimit
                ) else {
                    if updatedTranscript.turns[turnIndex].responseSpans[spanIndex].fullRenderGroupedHistoryCache != nil {
                        updatedTranscript.turns[turnIndex].responseSpans[spanIndex].fullRenderGroupedHistoryCache = nil
                    }
                    continue
                }
                didCollapseTurn = true
                if let cache = span.fullRenderGroupedHistoryCache,
                   cache.detailedToolTailLimit == detailedToolTailLimit,
                   cache.collapseDigest == plan.collapseDigest,
                   cache.activityRevision == span.activityRevision
                {
                    continue
                }
                onSummaryRebuild?(turn.id)
                let summary = groupedHistorySummary(
                    for: plan.groupedPrefix,
                    summarySourceBlocks: plan.collapsedPrefix,
                    context: context
                )
                updatedTranscript.turns[turnIndex].responseSpans[spanIndex].fullRenderGroupedHistoryCache = .init(
                    detailedToolTailLimit: detailedToolTailLimit,
                    collapseDigest: plan.collapseDigest,
                    activityRevision: span.activityRevision,
                    summary: summary
                )
            }
            if didCollapseTurn {
                let frozenLimit = normalizedFrozenDetailedToolTailLimit(for: updatedTranscript.turns[turnIndex])
                if frozenLimit == nil || detailedToolTailLimit < (frozenLimit ?? Int.max) {
                    updatedTranscript.turns[turnIndex].frozenDetailedToolTailLimit = detailedToolTailLimit
                }
            }
        }
        return updatedTranscript
    }

    static func canReuseGroupedHistoryState(
        for turn: AgentTranscriptTurn,
        detailedToolTailLimit: Int
    ) -> Bool {
        let isEligible = turn.retentionTier == .full
            && turn.isCompleted
            && !turn.responseSpans.contains(where: { $0.lifecycle == .open })
        guard isEligible else {
            return turn.responseSpans.allSatisfy { $0.fullRenderGroupedHistoryCache == nil }
        }
        if let frozenLimit = normalizedFrozenDetailedToolTailLimit(for: turn) {
            guard frozenLimit == detailedToolTailLimit else { return false }
            return turn.responseSpans.allSatisfy { span in
                (
                    span.fullRenderGroupedHistoryCache?.detailedToolTailLimit == detailedToolTailLimit
                        && span.fullRenderGroupedHistoryCache?.activityRevision == span.activityRevision
                )
                    || span.fullRenderGroupedHistoryCache == nil
            }
        }
        return standaloneToolBlockCount(for: turn) <= detailedToolTailLimit
            && turn.responseSpans.allSatisfy { $0.fullRenderGroupedHistoryCache == nil }
    }

    package static func build(
        from transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none,
        context: AgentToolResultProcessingContext? = nil
    ) -> AgentTranscriptProjection {
        buildWithCaches(
            from: transcript,
            protection: protection,
            turnCaches: [:],
            context: context
        ).projection
    }

    package static func buildWithCaches(
        from transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        context: AgentToolResultProcessingContext? = nil,
        replyPresentation: Bool = false,
        onReplyClassification: ((UUID) -> Void)? = nil
    ) -> AgentTranscriptProjectionBuildResult {
        buildProjection(
            from: transcript,
            protection: protection,
            reusablePrefix: nil,
            turnCaches: turnCaches,
            processingContext: context,
            replyPresentation: replyPresentation,
            onReplyClassification: onReplyClassification
        )
    }

    package struct FinalFullTurnProjectionUpdateResult {
        package let baseProjection: AgentTranscriptProjection
        package let workingProjection: AgentTranscriptProjection
        package let updatedTurnCaches: [UUID: AgentTranscriptTurnProjectionCache]
    }

    /// The newest full turn takes its share first. If its tool count and frozen cap are
    /// unchanged, no older turn can gain or lose detail. Both incremental paths rely on this.
    private static func stableFinalTurnBudget(
        from transcript: AgentTranscript,
        previous: AgentTranscript,
        displayedFinalTurn: AgentTranscriptTurn? = nil
    ) -> (AgentTranscriptTurn, AgentTranscriptTurn, Int)? {
        guard transcript.turns.count == previous.turns.count,
              let old = displayedFinalTurn ?? previous.turns.last,
              let new = transcript.turns.last,
              old.id == new.id, old.retentionTier == .full, new.retentionTier == .full
        else { return nil }
        let tools = standaloneToolBlockCount(for: new)
        let frozen = normalizedFrozenDetailedToolTailLimit(for: new)
        guard standaloneToolBlockCount(for: old) == tools,
              normalizedFrozenDetailedToolTailLimit(for: old) == frozen else { return nil }
        return (old, new, min(frozen ?? tools, globalDetailedToolTailLimit))
    }

    struct FinalFullTurnChange {
        let previous: AgentTranscriptTurn
        let current: AgentTranscriptTurn
        let limit: Int

        /// Checking whether old aliases can be reused must not count either turn.
        var rowDelta: Int {
            fullTurnVisibleRowCount(for: current, detailedToolTailLimit: limit, replyPresentation: true)
                - fullTurnVisibleRowCount(for: previous, detailedToolTailLimit: limit, replyPresentation: true)
        }
    }

    /// The sanitizer certifies the prefix. A full final turn contributes to both counts,
    /// including when all preceding turns have already been archived.
    static func finalFullTurnChange(
        from transcript: AgentTranscript, previous: AgentTranscript, reusedTurnCount: Int
    ) -> FinalFullTurnChange? {
        guard reusedTurnCount > 0, reusedTurnCount >= transcript.turns.count - 1,
              let (old, new, limit) = stableFinalTurnBudget(from: transcript, previous: previous)
        else { return nil }
        return FinalFullTurnChange(previous: old, current: new, limit: limit)
    }

    /// Update only a changed full final turn. Its previous aliases must come from the
    /// displayed turn, which can predate several hidden canonical updates.
    package static func buildUpdatingFinalFullTurn(
        from transcript: AgentTranscript,
        previousTranscript: AgentTranscript,
        previousBaseProjection: AgentTranscriptProjection,
        displayedFinalTurn: AgentTranscriptTurn? = nil,
        previousWorkingProjection: AgentTranscriptProjection,
        previousProtection: AgentTranscriptProjectionProtection,
        protection: AgentTranscriptProjectionProtection,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        context: AgentToolResultProcessingContext? = nil,
        replyPresentation: Bool = true
    ) -> FinalFullTurnProjectionUpdateResult? {
        guard protection == previousProtection,
              let (previousFinal, currentFinal, finalTailLimit) = stableFinalTurnBudget(
                  from: transcript, previous: previousTranscript, displayedFinalTurn: displayedFinalTurn
              )
        else { return nil }

        let buildContext = AgentTranscriptProjectionBuildContext(
            processingContext: context ?? AgentToolResultProcessingContext(),
            replyPresentation: replyPresentation
        )
        let newFinalBlocks = blocksForTurn(
            currentFinal,
            archived: false,
            detailedToolTailLimit: finalTailLimit,
            context: buildContext,
            protectDetachedFocus: false
        )
        // Tool blocks can straddle a row from another response span. The working rows,
        // unlike the blocks that contain them, must remain in source sequence order.
        let newFinalRows = projectionRows(for: newFinalBlocks).sorted { $0.sequenceIndex < $1.sequenceIndex }

        // Trim only the trailing blocks/rows belonging to the final turn.
        var workingBlocks = previousBaseProjection.workingBlocks
        var oldFinalBlocksStart = workingBlocks.count
        while oldFinalBlocksStart > 0, workingBlocks[oldFinalBlocksStart - 1].turnID == currentFinal.id {
            oldFinalBlocksStart -= 1
        }
        let oldFinalBlocks = Array(workingBlocks[oldFinalBlocksStart...])
        workingBlocks.removeSubrange(oldFinalBlocksStart...)
        workingBlocks.append(contentsOf: newFinalBlocks)

        let oldFinalRowCount = oldFinalBlocks.reduce(0) { $0 + projectionRows(for: $1).count }
        var workingRows = previousBaseProjection.workingRows
        if oldFinalRowCount > 0, oldFinalRowCount <= workingRows.count {
            workingRows.removeLast(oldFinalRowCount)
        } else if oldFinalRowCount > 0 {
            let oldRowIDs = Set(oldFinalBlocks.flatMap(projectionRows(for:)).map(\.id))
            workingRows.removeAll { oldRowIDs.contains($0.id) }
        }
        workingRows.append(contentsOf: newFinalRows)

        var oldTurnRowAnchors: [UUID: AgentTranscriptAnchor] = [:]
        registerAnchors(for: previousFinal, blocks: oldFinalBlocks, into: &oldTurnRowAnchors)
        var newTurnRowAnchors: [UUID: AgentTranscriptAnchor] = [:]
        registerAnchors(for: currentFinal, blocks: newFinalBlocks, into: &newTurnRowAnchors)

        var oldTurnBlockAnchors: [AgentTranscriptAnchor: String] = [:]
        registerBlockAnchors(for: previousFinal, blocks: oldFinalBlocks, replyPresentation: replyPresentation, into: &oldTurnBlockAnchors)
        var newTurnBlockAnchors: [AgentTranscriptAnchor: String] = [:]
        registerBlockAnchors(for: currentFinal, blocks: newFinalBlocks, replyPresentation: replyPresentation, into: &newTurnBlockAnchors)

        // Streaming text deltas can keep the existing dictionaries when identities stay fixed.
        let rowAnchorsChanged = oldTurnRowAnchors != newTurnRowAnchors
        var baseRowAnchorIndex = previousBaseProjection.rowAnchorIndex
        if rowAnchorsChanged {
            for key in oldTurnRowAnchors.keys where newTurnRowAnchors[key] == nil {
                baseRowAnchorIndex.removeValue(forKey: key)
            }
            baseRowAnchorIndex.merge(newTurnRowAnchors) { _, updated in updated }
        }

        // The base index retains raw source aliases. The working index contains visible rows.
        let previousFinalRows = previousBaseProjection.workingRows.suffix(oldFinalRowCount)
        var workingRowAnchorIndex = previousWorkingProjection.rowAnchorIndex
        if rowAnchorsChanged || !previousFinalRows.elementsEqual(newFinalRows, by: { $0.id == $1.id }) {
            for row in projectionRows(for: oldFinalBlocks) {
                workingRowAnchorIndex.removeValue(forKey: row.id)
            }
            for row in newFinalRows {
                workingRowAnchorIndex[row.id] = newTurnRowAnchors[row.id]
            }
        }

        let baseAnchorBlockIndex: [AgentTranscriptAnchor: String]
        let workingAnchorBlockIndex: [AgentTranscriptAnchor: String]
        if oldTurnBlockAnchors == newTurnBlockAnchors {
            baseAnchorBlockIndex = previousBaseProjection.anchorBlockIndex
            workingAnchorBlockIndex = previousWorkingProjection.anchorBlockIndex
        } else {
            var updatedBase = previousBaseProjection.anchorBlockIndex
            var updatedWorking = previousWorkingProjection.anchorBlockIndex
            for key in oldTurnBlockAnchors.keys where newTurnBlockAnchors[key] == nil {
                updatedBase.removeValue(forKey: key)
                updatedWorking.removeValue(forKey: key)
            }
            for (key, value) in newTurnBlockAnchors {
                updatedBase[key] = value
                updatedWorking[key] = value
            }
            baseAnchorBlockIndex = updatedBase
            workingAnchorBlockIndex = updatedWorking
        }

        let baseProjection = AgentTranscriptProjection(
            workingBlocks: workingBlocks,
            archivedBlocks: previousBaseProjection.archivedBlocks,
            workingRows: workingRows,
            archivedRows: previousBaseProjection.archivedRows,
            rowAnchorIndex: baseRowAnchorIndex,
            anchorBlockIndex: baseAnchorBlockIndex,
            workingUnitCount: workingBlocks.count
        )
        let workingProjection = AgentTranscriptProjection(
            workingBlocks: workingBlocks,
            workingRows: workingRows,
            rowAnchorIndex: workingRowAnchorIndex,
            anchorBlockIndex: workingAnchorBlockIndex,
            workingUnitCount: workingBlocks.count
        )
        var updatedCaches = turnCaches
        if currentFinal.isCompleted, currentFinal.id != protection.protectedTurnID {
            updatedCaches[currentFinal.id] = projectionCache(
                for: currentFinal,
                token: validationToken(
                    for: currentFinal,
                    replyPresentation: replyPresentation,
                    effectiveTailLimit: finalTailLimit
                ),
                workingBlocks: newFinalBlocks,
                archivedBlocks: [],
                workingRows: newFinalRows,
                archivedRows: [],
                rowAnchorIndex: newTurnRowAnchors,
                anchorBlockIndex: newTurnBlockAnchors
            )
        } else if updatedCaches[currentFinal.id] != nil {
            updatedCaches.removeValue(forKey: currentFinal.id)
        }
        return FinalFullTurnProjectionUpdateResult(
            baseProjection: baseProjection,
            workingProjection: workingProjection,
            updatedTurnCaches: updatedCaches
        )
    }

    package static func buildReusingFrozenPrefix(
        from transcript: AgentTranscript,
        previousTranscript: AgentTranscript,
        previousProjection: AgentTranscriptProjection,
        previousProtection: AgentTranscriptProjectionProtection,
        previousReplyPresentation: Bool = false,
        protection: AgentTranscriptProjectionProtection = .none,
        reusableFrozenPrefixTurnCount: Int,
        validatedEqualPrefixTurnCount: Int = 0,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache] = [:],
        context: AgentToolResultProcessingContext? = nil,
        replyPresentation: Bool = false
    ) -> AgentTranscriptProjectionBuildResult? {
        guard reusableFrozenPrefixTurnCount > 0,
              protection == previousProtection,
              replyPresentation == previousReplyPresentation,
              AgentTranscriptIO.validatedReusableFrozenPrefixTurnCount(in: transcript) == reusableFrozenPrefixTurnCount,
              previousTranscript.turns.count >= reusableFrozenPrefixTurnCount,
              transcript.turns.count > reusableFrozenPrefixTurnCount,
              validatedEqualPrefixTurnCount >= reusableFrozenPrefixTurnCount
              || previousTranscript.turns.prefix(reusableFrozenPrefixTurnCount).elementsEqual(
                  transcript.turns.prefix(reusableFrozenPrefixTurnCount)
              )
        else {
            return nil
        }
        let reusablePrefix: ReusableProjectionPrefix
        let previousSuffixTurns = previousTranscript.turns.dropFirst(reusableFrozenPrefixTurnCount)
        if previousSuffixTurns.allSatisfy({ $0.retentionTier == .full }) {
            reusablePrefix = reusableProjectionPrefixRemovingFullSuffix(
                from: previousProjection,
                suffixTurns: previousSuffixTurns,
                turnCount: reusableFrozenPrefixTurnCount,
                replyPresentation: previousReplyPresentation
            )
        } else {
            let prefixTurnIDs = Set(transcript.turns.prefix(reusableFrozenPrefixTurnCount).map(\.id))
            reusablePrefix = reusableProjectionPrefix(
                from: previousProjection,
                turnIDs: prefixTurnIDs,
                turnCount: reusableFrozenPrefixTurnCount
            )
        }
        return buildProjection(
            from: transcript,
            protection: protection,
            reusablePrefix: reusablePrefix,
            // Historical-mode cache tokens predate presentation revision fields;
            // retain its previous suffix-rebuild behavior rather than reusing them.
            turnCaches: replyPresentation ? turnCaches : [:],
            processingContext: context,
            replyPresentation: replyPresentation
        )
    }

    static func buildProjection(
        from transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection,
        reusablePrefix: ReusableProjectionPrefix?,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        processingContext: AgentToolResultProcessingContext? = nil,
        replyPresentation: Bool = false,
        onReplyClassification: ((UUID) -> Void)? = nil
    ) -> AgentTranscriptProjectionBuildResult {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
        #endif
        let context = AgentTranscriptProjectionBuildContext(processingContext: processingContext ?? AgentToolResultProcessingContext(), replyPresentation: replyPresentation)
        let detailedToolTailLimits = detailedToolTailLimits(for: transcript)
        var workingBlocks: [AgentTranscriptRenderBlock] = reusablePrefix?.workingBlocks ?? []
        var archivedBlocks: [AgentTranscriptRenderBlock] = reusablePrefix?.archivedBlocks ?? []
        var workingRows: [AgentChatItem] = reusablePrefix?.workingRows ?? []
        var archivedRows: [AgentChatItem] = reusablePrefix?.archivedRows ?? []
        let initialArchivedRowCount = archivedRows.count
        var rowAnchorIndex: [UUID: AgentTranscriptAnchor] = reusablePrefix?.rowAnchorIndex ?? [:]
        var anchorBlockIndex: [AgentTranscriptAnchor: String] = reusablePrefix?.anchorBlockIndex ?? [:]
        let protectedTurnID = protection.protectedTurnID
        var updatedTurnCaches: [UUID: AgentTranscriptTurnProjectionCache]
        if turnCaches.isEmpty {
            updatedTurnCaches = [:]
        } else {
            let transcriptTurnIDs = Set(transcript.turns.map(\.id))
            updatedTurnCaches = turnCaches.filter { transcriptTurnIDs.contains($0.key) }
        }
        var cacheHitCount = 0

        for turn in transcript.turns.dropFirst(reusablePrefix?.turnCount ?? 0) {
            if let cachedProjection = cachedProjection(
                for: turn,
                protectedTurnID: protectedTurnID,
                turnCaches: updatedTurnCaches,
                replyPresentation: replyPresentation,
                effectiveTailLimit: detailedToolTailLimits[turn.id] ?? 0
            ) {
                appendCachedProjectionState(
                    cachedProjection,
                    workingBlocks: &workingBlocks,
                    archivedBlocks: &archivedBlocks,
                    workingRows: &workingRows,
                    archivedRows: &archivedRows,
                    rowAnchorIndex: &rowAnchorIndex,
                    anchorBlockIndex: &anchorBlockIndex
                )
                cacheHitCount += 1
                continue
            }

            let appendedState = appendProjectionState(
                for: turn,
                detailedToolTailLimit: detailedToolTailLimits[turn.id] ?? 0,
                context: context,
                replyPresentation: replyPresentation,
                onReplyClassification: onReplyClassification,
                workingBlocks: &workingBlocks,
                archivedBlocks: &archivedBlocks,
                workingRows: &workingRows,
                archivedRows: &archivedRows,
                rowAnchorIndex: &rowAnchorIndex,
                anchorBlockIndex: &anchorBlockIndex
            )
            if turn.isCompleted, turn.id != protectedTurnID {
                updatedTurnCaches[turn.id] = projectionCache(
                    for: turn,
                    token: validationToken(for: turn, replyPresentation: replyPresentation, effectiveTailLimit: detailedToolTailLimits[turn.id] ?? 0),
                    workingBlocks: appendedState.workingBlocks,
                    archivedBlocks: appendedState.archivedBlocks,
                    workingRows: appendedState.workingRows,
                    archivedRows: appendedState.archivedRows,
                    rowAnchorIndex: appendedState.rowAnchorIndex,
                    anchorBlockIndex: appendedState.anchorBlockIndex
                )
            } else if !turn.isCompleted {
                updatedTurnCaches.removeValue(forKey: turn.id)
            }
        }

        workingRows.sort { lhs, rhs in lhs.sequenceIndex < rhs.sequenceIndex }
        if archivedRows.count != initialArchivedRowCount {
            archivedRows.sort { lhs, rhs in lhs.sequenceIndex < rhs.sequenceIndex }
        }
        let projection = AgentTranscriptProjection(
            workingBlocks: workingBlocks,
            archivedBlocks: archivedBlocks,
            workingRows: workingRows,
            archivedRows: archivedRows,
            rowAnchorIndex: rowAnchorIndex,
            anchorBlockIndex: anchorBlockIndex,
            workingUnitCount: workingBlocks.count
        )
        #if DEBUG
            let workingRowTail = Array(workingRows.suffix(8)).map(debugRowSummary).joined(separator: ", ")
            let workingBlockTail = Array(workingBlocks.suffix(8)).map(debugBlockSummary).joined(separator: " | ")
            if CodexDebugLogging.isEnabled {
                print(
                    "[AgentTranscriptProjection] build turns=\(transcript.turns.count) workingRows=\(workingRows.count) workingBlocks=\(workingBlocks.count) reusedPrefixTurns=\(reusablePrefix?.turnCount ?? 0) cacheHits=\(cacheHitCount) workingRowTail=[\(workingRowTail)] workingBlockTail=[\(workingBlockTail)]"
                )
            }
            if AgentTranscriptDebugInstrumentation.isEnabled {
                AgentTranscriptDebugInstrumentation.emitProjectionBuild(.init(
                    turnCount: transcript.turns.count,
                    reusedPrefixTurnCount: reusablePrefix?.turnCount ?? 0,
                    cacheHitCount: cacheHitCount,
                    workingBlockCount: workingBlocks.count,
                    archivedBlockCount: archivedBlocks.count,
                    workingRowCount: workingRows.count,
                    archivedRowCount: archivedRows.count,
                    workingUnitCount: projection.workingUnitCount,
                    durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                ))
            }
        #endif
        return AgentTranscriptProjectionBuildResult(
            projection: projection,
            updatedTurnCaches: updatedTurnCaches
        )
    }

    package static func updatedTurnCaches(
        for transcript: AgentTranscript,
        projection: AgentTranscriptProjection,
        protection: AgentTranscriptProjectionProtection = .none,
        existingTurnCaches: [UUID: AgentTranscriptTurnProjectionCache] = [:],
        replyPresentation: Bool = false
    ) -> [UUID: AgentTranscriptTurnProjectionCache] {
        let transcriptTurnIDs = Set(transcript.turns.map(\.id))
        let protectedTurnID = protection.protectedTurnID
        let tailLimits = detailedToolTailLimits(for: transcript)
        var updatedTurnCaches = existingTurnCaches.filter { transcriptTurnIDs.contains($0.key) }
        // Group the whole-projection collections once; per-turn filters would make this O(turns × blocks).
        let workingBlocksByTurn = Dictionary(grouping: projection.workingBlocks, by: \.turnID)
        let archivedBlocksByTurn = Dictionary(grouping: projection.archivedBlocks, by: \.turnID)
        var rowAnchorsByTurn: [UUID: [UUID: AgentTranscriptAnchor]] = [:]
        for (rowID, anchor) in projection.rowAnchorIndex {
            rowAnchorsByTurn[turnID(for: anchor), default: [:]][rowID] = anchor
        }
        var anchorBlocksByTurn: [UUID: [AgentTranscriptAnchor: String]] = [:]
        for (anchor, blockID) in projection.anchorBlockIndex {
            anchorBlocksByTurn[turnID(for: anchor), default: [:]][anchor] = blockID
        }
        for turn in transcript.turns {
            guard turn.isCompleted else {
                updatedTurnCaches.removeValue(forKey: turn.id)
                continue
            }
            guard turn.id != protectedTurnID else { continue }
            let turnWorkingBlocks = workingBlocksByTurn[turn.id] ?? []
            let turnArchivedBlocks = archivedBlocksByTurn[turn.id] ?? []
            updatedTurnCaches[turn.id] = projectionCache(
                for: turn,
                token: validationToken(for: turn, replyPresentation: replyPresentation, effectiveTailLimit: tailLimits[turn.id] ?? 0),
                workingBlocks: turnWorkingBlocks,
                archivedBlocks: turnArchivedBlocks,
                workingRows: projectionRows(for: turnWorkingBlocks),
                archivedRows: projectionRows(for: turnArchivedBlocks),
                rowAnchorIndex: rowAnchorsByTurn[turn.id] ?? [:],
                anchorBlockIndex: anchorBlocksByTurn[turn.id] ?? [:]
            )
        }
        return updatedTurnCaches
    }

    package static func rows(for turn: AgentTranscriptTurn, archived: Bool, isLatestTurn: Bool = true) -> [AgentChatItem] {
        if turn.retentionTier != .full {
            return compactedRows(for: turn)
        }
        let context = AgentTranscriptProjectionBuildContext()
        return blocks(
            for: turn,
            archived: archived,
            isLatestTurn: isLatestTurn,
            context: context
        ).flatMap(projectionRows(for:))
    }

    package static func estimatedWorkingUnitCount(for transcript: AgentTranscript) -> Int {
        let detailedToolTailLimits = detailedToolTailLimits(for: transcript)
        return transcript.turns.reduce(into: 0) { partial, turn in
            guard turn.retentionTier != .archived else { return }
            partial += estimatedBlockCount(
                for: turn,
                detailedToolTailLimit: detailedToolTailLimits[turn.id] ?? 0
            )
        }
    }

    static func estimatedSummaryWorkingUnitContribution(for turn: AgentTranscriptTurn) -> Int {
        guard turn.retentionTier == .summary else { return 0 }
        // Must remain exactly equivalent to `estimatedBlockCount`'s `.summary` contribution:
        // summary archival subtracts this value locally instead of rebuilding full pressure.
        return compactTierCount(for: turn, countingRows: false)
    }

    package static func projectionCounts(for transcript: AgentTranscript, replyPresentation: Bool = false) -> AgentTranscriptProjectionCounts {
        let detailedToolTailLimits = detailedToolTailLimits(for: transcript)
        var workingVisibleRowCount = 0
        var archivedVisibleRowCount = 0
        for turn in transcript.turns {
            let visibleRowCount: Int = switch turn.retentionTier {
            case .full:
                fullTurnVisibleRowCount(
                    for: turn,
                    detailedToolTailLimit: detailedToolTailLimits[turn.id] ?? 0,
                    replyPresentation: replyPresentation
                )
            case .condensed, .summary:
                compactTierCount(for: turn, countingRows: true, replyPresentation: replyPresentation)
            case .archived:
                compactedVisibleRowCount(for: turn, replyPresentation: replyPresentation)
            }
            if turn.retentionTier == .archived {
                archivedVisibleRowCount += visibleRowCount
            } else {
                workingVisibleRowCount += visibleRowCount
            }
        }
        return .init(
            canonicalVisibleRowCount: workingVisibleRowCount + archivedVisibleRowCount,
            defaultPresentedRowCount: workingVisibleRowCount
        )
    }

    package static func projectionCounts(for projection: AgentTranscriptProjection) -> AgentTranscriptProjectionCounts {
        .init(
            canonicalVisibleRowCount: presentedItemCount(for: projection.workingBlocks)
                + presentedItemCount(for: projection.archivedBlocks),
            defaultPresentedRowCount: presentedItemCount(for: projection.workingBlocks)
        )
    }

    package static func projectionCounts(
        workingBlocks: [AgentTranscriptRenderBlock],
        archivedPresentedRowCount: Int
    ) -> AgentTranscriptProjectionCounts {
        let workingPresentedRowCount = presentedItemCount(for: workingBlocks)
        return .init(
            canonicalVisibleRowCount: workingPresentedRowCount + archivedPresentedRowCount,
            defaultPresentedRowCount: workingPresentedRowCount
        )
    }

    package static func workingProjection(from fullProjection: AgentTranscriptProjection) -> AgentTranscriptProjection {
        // Source aliases can remain outside the working rows even without archived history.
        var workingRowAnchorIndex: [UUID: AgentTranscriptAnchor] = [:]
        workingRowAnchorIndex.reserveCapacity(fullProjection.workingRows.count)
        for row in fullProjection.workingRows {
            if let anchor = fullProjection.rowAnchorIndex[row.id] {
                workingRowAnchorIndex[row.id] = anchor
            }
        }
        let workingBlockIDs = Set(fullProjection.workingBlocks.map(\.id))
        return .init(
            workingBlocks: fullProjection.workingBlocks,
            workingRows: fullProjection.workingRows,
            rowAnchorIndex: workingRowAnchorIndex,
            anchorBlockIndex: filteredAnchorBlockIndex(
                fullProjection.anchorBlockIndex,
                retaining: workingBlockIDs
            ),
            workingUnitCount: fullProjection.workingUnitCount
        )
    }

    package static func tailWindowedProjection(
        from projection: AgentTranscriptProjection,
        transcript: AgentTranscript,
        isExpanded: Bool,
        tailTurnLimit: Int = 120
    ) -> AgentTranscriptProjection {
        guard !isExpanded, tailTurnLimit > 0 else { return projection }
        var nonArchivedCount = 0
        for turn in transcript.turns where turn.retentionTier != .archived {
            nonArchivedCount += 1
            if nonArchivedCount > tailTurnLimit {
                break
            }
        }
        guard nonArchivedCount > tailTurnLimit else { return projection }
        let nonArchivedTurns = transcript.turns.filter { $0.retentionTier != .archived }

        let tailTurnIDs = Set(nonArchivedTurns.suffix(tailTurnLimit).map(\.id))
        let hiddenTurnIDs = Set(nonArchivedTurns.compactMap { turn -> UUID? in
            guard turn.isCompleted, !tailTurnIDs.contains(turn.id) else { return nil }
            return turn.id
        })
        guard !hiddenTurnIDs.isEmpty else { return projection }

        let hiddenBlocks = projection.workingBlocks.filter { hiddenTurnIDs.contains($0.turnID) }
        guard let firstHiddenBlock = hiddenBlocks.first else { return projection }
        let hiddenBlockIDs = Set(hiddenBlocks.map(\.id))
        let collapsedBlockID = "collapsed-range:\(firstHiddenBlock.turnID.uuidString)"
        let collapsedBlock = AgentTranscriptRenderBlock(
            id: collapsedBlockID,
            kind: .collapsedHistoryRange,
            turnID: firstHiddenBlock.turnID,
            retentionTier: firstHiddenBlock.retentionTier,
            rows: [],
            isArchived: false,
            primaryAnchor: firstHiddenBlock.primaryAnchor ?? .request(turnID: firstHiddenBlock.turnID),
            collapsedHistoryRange: .init(hiddenTurnCount: hiddenTurnIDs.count),
            defaultPresentation: .collapsed
        )

        var didInsertCollapsedBlock = false
        var windowedBlocks: [AgentTranscriptRenderBlock] = []
        windowedBlocks.reserveCapacity(projection.workingBlocks.count - hiddenBlocks.count + 1)
        for block in projection.workingBlocks {
            if hiddenBlockIDs.contains(block.id) {
                if !didInsertCollapsedBlock {
                    windowedBlocks.append(collapsedBlock)
                    didInsertCollapsedBlock = true
                }
                continue
            }
            windowedBlocks.append(block)
        }

        let visibleRowIDs = Set(windowedBlocks.flatMap(projectionRows(for:)).map(\.id))
        var anchorBlockIndex = projection.anchorBlockIndex
        for (anchor, blockID) in projection.anchorBlockIndex where hiddenBlockIDs.contains(blockID) {
            anchorBlockIndex[anchor] = collapsedBlockID
        }
        let visibleBlockIDs = Set(windowedBlocks.map(\.id)).union(projection.archivedBlocks.map(\.id))
        anchorBlockIndex = anchorBlockIndex.filter { visibleBlockIDs.contains($0.value) }

        return .init(
            workingBlocks: windowedBlocks,
            archivedBlocks: projection.archivedBlocks,
            workingRows: projection.workingRows.filter { visibleRowIDs.contains($0.id) },
            archivedRows: projection.archivedRows,
            rowAnchorIndex: projection.rowAnchorIndex,
            anchorBlockIndex: anchorBlockIndex,
            workingUnitCount: windowedBlocks.count
        )
    }

    package static func archivedSnapshot(from fullProjection: AgentTranscriptProjection) -> AgentArchivedTranscriptSnapshot {
        let archivedRowIDs = Set(fullProjection.archivedRows.map(\.id))
        let archivedBlockIDs = Set(fullProjection.archivedBlocks.map(\.id))
        return .init(
            blocks: fullProjection.archivedBlocks,
            rows: fullProjection.archivedRows,
            rowAnchorIndex: filteredRowAnchorIndex(
                fullProjection.rowAnchorIndex,
                retaining: archivedRowIDs
            ),
            anchorBlockIndex: filteredAnchorBlockIndex(
                fullProjection.anchorBlockIndex,
                retaining: archivedBlockIDs
            ),
            compressedItems: fullProjection.archivedRows.map { .single($0) },
            presentedRowCount: presentedItemCount(for: fullProjection.archivedBlocks),
            blockCount: fullProjection.archivedBlocks.count
        )
    }

    package static func projectedVisibleRowCount(for transcript: AgentTranscript) -> Int {
        projectionCounts(for: transcript).canonicalVisibleRowCount
    }

    package static func visibleToolResultRowIDs(in projection: AgentTranscriptProjection) -> Set<UUID> {
        var ids = Set<UUID>()
        ids.reserveCapacity(projection.workingRows.count + projection.archivedRows.count)
        for block in projection.workingBlocks {
            for row in block.rows where row.kind == .toolResult {
                ids.insert(row.id)
            }
        }
        for block in projection.archivedBlocks {
            for row in block.rows where row.kind == .toolResult {
                ids.insert(row.id)
            }
        }
        return ids
    }

    package static func blocks(for transcript: AgentTranscript) -> [AgentTranscriptRenderBlock] {
        let context = AgentTranscriptProjectionBuildContext()
        let detailedToolTailLimits = detailedToolTailLimits(for: transcript)
        return transcript.turns.flatMap { turn in
            let archived = turn.retentionTier == .archived
            return blocksForTurn(
                turn,
                archived: archived,
                detailedToolTailLimit: detailedToolTailLimits[turn.id] ?? 0,
                context: context,
                protectDetachedFocus: false
            )
        }
    }

    static func projectionRows(for block: AgentTranscriptRenderBlock) -> [AgentChatItem] {
        switch block.kind {
        case .groupedHistory:
            []
        case .request, .activityCluster, .standaloneAssistant, .standaloneTool, .standaloneNote, .middleSummary, .conclusion:
            block.rows
        case .collapsedHistoryRange:
            []
        }
    }

    static func projectionRows(for blocks: [AgentTranscriptRenderBlock]) -> [AgentChatItem] {
        blocks.flatMap(projectionRows(for:))
    }

    static func reusableProjectionPrefix(
        from projection: AgentTranscriptProjection,
        turnIDs: Set<UUID>,
        turnCount: Int
    ) -> ReusableProjectionPrefix {
        let workingBlocks = projection.workingBlocks.filter { turnIDs.contains($0.turnID) }
        let archivedBlocks = projection.archivedBlocks.filter { turnIDs.contains($0.turnID) }
        let reusableWorkingRowIDs = Set(workingBlocks.flatMap(projectionRows(for:)).map(\.id))
        let reusableArchivedRowIDs = Set(archivedBlocks.flatMap(projectionRows(for:)).map(\.id))
        let rowAnchorIndex = projection.rowAnchorIndex.filter { turnIDs.contains(turnID(for: $0.value)) }
        return ReusableProjectionPrefix(
            turnCount: turnCount,
            workingBlocks: workingBlocks,
            archivedBlocks: archivedBlocks,
            workingRows: projection.workingRows.filter { reusableWorkingRowIDs.contains($0.id) },
            archivedRows: projection.archivedRows.filter { reusableArchivedRowIDs.contains($0.id) },
            rowAnchorIndex: rowAnchorIndex,
            anchorBlockIndex: projection.anchorBlockIndex.filter { turnIDs.contains(turnID(for: $0.key)) }
        )
    }

    static func reusableProjectionPrefixRemovingFullSuffix(
        from projection: AgentTranscriptProjection,
        suffixTurns: ArraySlice<AgentTranscriptTurn>,
        turnCount: Int,
        replyPresentation: Bool
    ) -> ReusableProjectionPrefix {
        let suffixTurnIDs = Set(suffixTurns.map(\.id))
        var keptWorkingBlocks: [AgentTranscriptRenderBlock] = []
        keptWorkingBlocks.reserveCapacity(projection.workingBlocks.count)
        var removedWorkingBlocksByTurn: [UUID: [AgentTranscriptRenderBlock]] = [:]
        var removedWorkingRowIDs = Set<UUID>()
        for block in projection.workingBlocks {
            if suffixTurnIDs.contains(block.turnID) {
                removedWorkingBlocksByTurn[block.turnID, default: []].append(block)
                for row in projectionRows(for: block) {
                    removedWorkingRowIDs.insert(row.id)
                }
            } else {
                keptWorkingBlocks.append(block)
            }
        }
        let keptWorkingRows = removedWorkingRowIDs.isEmpty
            ? projection.workingRows
            : projection.workingRows.filter { !removedWorkingRowIDs.contains($0.id) }
        var rowAnchorIndex = projection.rowAnchorIndex
        var anchorBlockIndex = projection.anchorBlockIndex
        for turn in suffixTurns {
            let blocks = removedWorkingBlocksByTurn[turn.id] ?? []
            var turnRowAnchors: [UUID: AgentTranscriptAnchor] = [:]
            registerAnchors(for: turn, blocks: blocks, into: &turnRowAnchors)
            for key in turnRowAnchors.keys {
                rowAnchorIndex.removeValue(forKey: key)
            }
            var turnBlockAnchors: [AgentTranscriptAnchor: String] = [:]
            registerBlockAnchors(for: turn, blocks: blocks, replyPresentation: replyPresentation, into: &turnBlockAnchors)
            for key in turnBlockAnchors.keys {
                anchorBlockIndex.removeValue(forKey: key)
            }
        }
        return ReusableProjectionPrefix(
            turnCount: turnCount,
            workingBlocks: keptWorkingBlocks,
            archivedBlocks: projection.archivedBlocks,
            workingRows: keptWorkingRows,
            archivedRows: projection.archivedRows,
            rowAnchorIndex: rowAnchorIndex,
            anchorBlockIndex: anchorBlockIndex
        )
    }

    static func appendProjectionState(
        for turn: AgentTranscriptTurn,
        detailedToolTailLimit: Int,
        context: AgentTranscriptProjectionBuildContext,
        replyPresentation: Bool,
        onReplyClassification: ((UUID) -> Void)?,
        workingBlocks: inout [AgentTranscriptRenderBlock],
        archivedBlocks: inout [AgentTranscriptRenderBlock],
        workingRows: inout [AgentChatItem],
        archivedRows: inout [AgentChatItem],
        rowAnchorIndex: inout [UUID: AgentTranscriptAnchor],
        anchorBlockIndex: inout [AgentTranscriptAnchor: String]
    ) -> AppendedProjectionState {
        let archived = turn.retentionTier == .archived
        if replyPresentation, !archived {
            onReplyClassification?(turn.id)
        }
        let blocks = blocksForTurn(
            turn,
            archived: archived,
            detailedToolTailLimit: detailedToolTailLimit,
            context: context,
            protectDetachedFocus: false
        )
        var appendedWorkingBlocks: [AgentTranscriptRenderBlock] = []
        var appendedArchivedBlocks: [AgentTranscriptRenderBlock] = []
        var appendedWorkingRows: [AgentChatItem] = []
        var appendedArchivedRows: [AgentChatItem] = []
        for block in blocks {
            let projectedRows = projectionRows(for: block)
            if archived {
                archivedBlocks.append(block)
                archivedRows.append(contentsOf: projectedRows)
                appendedArchivedBlocks.append(block)
                appendedArchivedRows.append(contentsOf: projectedRows)
            } else {
                workingBlocks.append(block)
                workingRows.append(contentsOf: projectedRows)
                appendedWorkingBlocks.append(block)
                appendedWorkingRows.append(contentsOf: projectedRows)
            }
        }

        var appendedRowAnchorIndex: [UUID: AgentTranscriptAnchor] = [:]
        registerAnchors(for: turn, blocks: blocks, into: &appendedRowAnchorIndex)
        rowAnchorIndex.merge(appendedRowAnchorIndex) { _, new in new }

        var appendedAnchorBlockIndex: [AgentTranscriptAnchor: String] = [:]
        registerBlockAnchors(for: turn, blocks: blocks, replyPresentation: replyPresentation, into: &appendedAnchorBlockIndex)
        anchorBlockIndex.merge(appendedAnchorBlockIndex) { _, new in new }

        return AppendedProjectionState(
            workingBlocks: appendedWorkingBlocks,
            archivedBlocks: appendedArchivedBlocks,
            workingRows: appendedWorkingRows,
            archivedRows: appendedArchivedRows,
            rowAnchorIndex: appendedRowAnchorIndex,
            anchorBlockIndex: appendedAnchorBlockIndex
        )
    }

    package static func validationToken(for turn: AgentTranscriptTurn, replyPresentation: Bool = false, effectiveTailLimit: Int? = nil) -> AgentTranscriptTurnProjectionCache.ValidationToken {
        .init(
            turnID: turn.id,
            request: turn.request,
            retentionTier: turn.retentionTier,
            isCompleted: turn.isCompleted,
            responseSpanCount: turn.responseSpans.count,
            activityCount: turn.responseSpans.reduce(0) { $0 + $1.activities.count },
            conclusionActivityID: turn.conclusionActivityID,
            frozenDetailedToolTailLimit: turn.frozenDetailedToolTailLimit,
            replyPresentation: replyPresentation,
            activityRevisions: replyPresentation ? turn.responseSpans.map(\.activityRevision) : [],
            effectiveTailLimit: replyPresentation ? effectiveTailLimit : nil,
            presentationSummary: replyPresentation ? turn.summary : nil,
            presentationCompletedAt: replyPresentation ? turn.completedAt : nil,
            presentationLastActivityAt: replyPresentation ? turn.lastActivityAt : nil,
            presentationStartedAt: replyPresentation ? turn.startedAt : nil,
            presentationSpanSummaries: replyPresentation ? turn.responseSpans.map(\.collapsedSummary) : []
        )
    }

    static func cachedProjection(
        for turn: AgentTranscriptTurn,
        protectedTurnID: UUID?,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        replyPresentation: Bool = false,
        effectiveTailLimit: Int? = nil
    ) -> AgentTranscriptTurnProjectionCache? {
        guard turn.isCompleted,
              turn.id != protectedTurnID,
              let cachedProjection = turnCaches[turn.id],
              cachedProjection.token == validationToken(for: turn, replyPresentation: replyPresentation, effectiveTailLimit: effectiveTailLimit)
        else {
            return nil
        }
        return cachedProjection
    }

    static func appendCachedProjectionState(
        _ cachedProjection: AgentTranscriptTurnProjectionCache,
        workingBlocks: inout [AgentTranscriptRenderBlock],
        archivedBlocks: inout [AgentTranscriptRenderBlock],
        workingRows: inout [AgentChatItem],
        archivedRows: inout [AgentChatItem],
        rowAnchorIndex: inout [UUID: AgentTranscriptAnchor],
        anchorBlockIndex: inout [AgentTranscriptAnchor: String]
    ) {
        workingBlocks.append(contentsOf: cachedProjection.workingBlocks)
        archivedBlocks.append(contentsOf: cachedProjection.archivedBlocks)
        workingRows.append(contentsOf: cachedProjection.workingRows)
        archivedRows.append(contentsOf: cachedProjection.archivedRows)
        rowAnchorIndex.merge(cachedProjection.rowAnchorIndex) { _, new in new }
        anchorBlockIndex.merge(cachedProjection.anchorBlockIndex) { _, new in new }
    }

    static func projectionCache(
        for turn: AgentTranscriptTurn,
        token: AgentTranscriptTurnProjectionCache.ValidationToken,
        workingBlocks: [AgentTranscriptRenderBlock],
        archivedBlocks: [AgentTranscriptRenderBlock],
        workingRows: [AgentChatItem],
        archivedRows: [AgentChatItem],
        rowAnchorIndex: [UUID: AgentTranscriptAnchor],
        anchorBlockIndex: [AgentTranscriptAnchor: String]
    ) -> AgentTranscriptTurnProjectionCache {
        AgentTranscriptTurnProjectionCache(
            token: token,
            workingBlocks: workingBlocks,
            archivedBlocks: archivedBlocks,
            workingRows: workingRows,
            archivedRows: archivedRows,
            rowAnchorIndex: rowAnchorIndex.filter { turnID(for: $0.value) == turn.id },
            anchorBlockIndex: anchorBlockIndex.filter { turnID(for: $0.key) == turn.id }
        )
    }

    package static func blocks(for turn: AgentTranscriptTurn, archived: Bool, isLatestTurn: Bool = true) -> [AgentTranscriptRenderBlock] {
        let context = AgentTranscriptProjectionBuildContext()
        return blocks(
            for: turn,
            archived: archived,
            isLatestTurn: isLatestTurn,
            context: context
        )
    }

    static func blocks(
        for turn: AgentTranscriptTurn,
        archived: Bool,
        isLatestTurn: Bool,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        _ = isLatestTurn
        return blocksForTurn(
            turn,
            archived: archived,
            detailedToolTailLimit: effectiveDetailedToolTailLimit(for: turn),
            context: context,
            protectDetachedFocus: false
        )
    }

    package static func blocks(for turn: AgentTranscriptTurn, archived: Bool, detailedToolTailLimit: Int) -> [AgentTranscriptRenderBlock] {
        let context = AgentTranscriptProjectionBuildContext()
        return blocksForTurn(
            turn,
            archived: archived,
            detailedToolTailLimit: detailedToolTailLimit,
            context: context,
            protectDetachedFocus: false
        )
    }

    package static func normalizedFrozenDetailedToolTailLimits(in transcript: AgentTranscript) -> AgentTranscript {
        var updatedTranscript = transcript
        for index in updatedTranscript.turns.indices {
            guard updatedTranscript.turns[index].retentionTier == .full,
                  updatedTranscript.turns[index].isCompleted
            else {
                updatedTranscript.turns[index].frozenDetailedToolTailLimit = nil
                continue
            }
            updatedTranscript.turns[index].frozenDetailedToolTailLimit =
                normalizedFrozenDetailedToolTailLimit(for: updatedTranscript.turns[index])
        }

        let detailedToolTailLimits = detailedToolTailLimits(for: updatedTranscript)
        for index in updatedTranscript.turns.indices {
            guard updatedTranscript.turns[index].retentionTier == .full,
                  updatedTranscript.turns[index].isCompleted
            else {
                updatedTranscript.turns[index].frozenDetailedToolTailLimit = nil
                continue
            }
            let detailedToolTailLimit = detailedToolTailLimits[updatedTranscript.turns[index].id] ?? 0
            updatedTranscript.turns[index].frozenDetailedToolTailLimit = groupedHistoryWouldCollapse(
                in: updatedTranscript.turns[index],
                detailedToolTailLimit: detailedToolTailLimit
            ) ? detailedToolTailLimit : nil
        }
        return updatedTranscript
    }

    struct ReplySpanToolState {
        var currentExecutionID: String?
        var hasCurrentExecution = false
        var previousWasCompanion = false
        var slot = -1
        var emittedKeys = Set<String>()
    }

    static func updateReplySpanToolState(
        _ state: inout ReplySpanToolState,
        activity: AgentTranscriptActivity,
        turn: AgentTranscriptTurn
    ) -> Int? {
        guard classify(activity: activity, in: turn) == .standaloneTool else {
            state.hasCurrentExecution = false
            state.previousWasCompanion = false
            return nil
        }
        let executionID = activity.toolExecution?.stableExecutionID
        if !state.hasCurrentExecution || state.currentExecutionID != executionID {
            let companion = isComputerUseCompanionLeaf(firstActivity: activity, stableExecutionID: executionID, emittedToolExecutionKeys: &state.emittedKeys)
            if !companion || !state.previousWasCompanion { state.slot += 1 }
            state.previousWasCompanion = companion
            state.currentExecutionID = executionID
            state.hasCurrentExecution = true
        }
        return state.slot
    }

    static func replyPresentationInfo(in turn: AgentTranscriptTurn, detailedToolTailLimit: Int) -> (ids: [UUID: Set<UUID>], buckets: [UUID: Int], toolSlots: [UUID: Int], ordinals: [UUID: Int], orderedBySpan: [UUID: [AgentTranscriptActivity]]) {
        var state: AgentTranscriptReplyClassifier.State = turn.request == nil ? .inactive : .awaitingReply
        var result: [UUID: Set<UUID>] = [:]
        var buckets: [UUID: Int] = [:]
        var orderedBySpan: [UUID: [AgentTranscriptActivity]] = [:]
        var toolSlots: [UUID: Int] = [:]
        var ordinals: [UUID: Int] = [:]
        var spanToolStates: [UUID: ReplySpanToolState] = [:]
        var bucket = 0
        // A provider's spans may overlap in transcript order. Classify the request's
        // activities together, with stable span/row tie breakers, rather than ending
        // a reply on a later tool from a span visited too early.
        let ordered = turn.responseSpans.enumerated().flatMap { spanIndex, span in
            span.activities.enumerated().map { activityIndex, activity in
                (spanIndex: spanIndex, activityIndex: activityIndex, spanID: span.id, activity: activity)
            }
        }.sorted { lhs, rhs in
            if lhs.activity.sequenceIndex != rhs.activity.sequenceIndex {
                return lhs.activity.sequenceIndex < rhs.activity.sequenceIndex
            }
            if lhs.activity.timestamp != rhs.activity.timestamp {
                return lhs.activity.timestamp < rhs.activity.timestamp
            }
            if lhs.spanIndex != rhs.spanIndex { return lhs.spanIndex < rhs.spanIndex }
            return lhs.activityIndex < rhs.activityIndex
        }
        for entry in ordered {
            orderedBySpan[entry.spanID, default: []].append(entry.activity)
        }
        var visibleAssistants = Set<UUID>()
        if turn.responseSpans.count > 1 {
            for span in turn.responseSpans {
                let activities = orderedBySpan[span.id] ?? []
                var emitted = Set<UUID>()
                let descriptors = fullSpanLeafDescriptors(for: span, in: turn, emittedConclusionActivityIDs: &emitted, preorderedActivities: activities)
                let content = descriptors.filter { $0.kind != .conclusion }
                let toolIndices = content.indices.filter { content[$0].kind == .standaloneTool || content[$0].kind == .activityCluster }
                var end = 0
                if !toolIndices.isEmpty {
                    if detailedToolTailLimit <= 0 {
                        end = content.count
                    } else if toolIndices.count > detailedToolTailLimit {
                        end = toolIndices[toolIndices.count - detailedToolTailLimit]
                        while end > 0, content[end - 1].kind != .standaloneTool, content[end - 1].kind != .activityCluster {
                            end -= 1
                        }
                    }
                }
                if turn.request == nil, end > 0, shouldBufferLeadingAssistant(in: content.prefix(end)), let id = content.first?.activityID {
                    visibleAssistants.insert(id)
                }
                for descriptor in content.dropFirst(end) where descriptor.kind == .standaloneAssistant {
                    if let id = descriptor.activityID { visibleAssistants.insert(id) }
                }
            }
        }
        for (ordinal, entry) in ordered.enumerated() {
            let activity = entry.activity
            ordinals[activity.id] = ordinal
            if isSuppressedActivity(activity) {
                if activity.itemKind == .toolCall || activity.itemKind == .toolResult { _ = state.consume(activity) }
                continue
            }
            if turn.responseSpans.count > 1,
               let slot = updateReplySpanToolState(&spanToolStates[entry.spanID, default: ReplySpanToolState()], activity: activity, turn: turn)
            {
                toolSlots[activity.id] = slot
            }
            buckets[activity.id] = bucket
            let isReply = state.consume(activity)
            if isReply { result[entry.spanID, default: []].insert(activity.id) }
            if isReply || visibleAssistants.contains(activity.id) || (activity.id == turn.conclusionActivityID && AgentDisplayableText.hasDisplayableBody(activity.text)) {
                bucket += 1
            }
        }
        if turn.responseSpans.count <= 1 || bucket == 0 { buckets.removeAll() }
        return (result, buckets, toolSlots, ordinals, orderedBySpan)
    }

    /// Internal for tests; production callers stay inside this enum.
    package static func groupedHistoryWouldCollapse(
        in turn: AgentTranscriptTurn,
        detailedToolTailLimit: Int,
        replyPresentation: Bool = false
    ) -> Bool {
        guard turn.retentionTier == .full else { return false }
        var emittedConclusionActivityIDs = Set<UUID>()
        for span in turn.responseSpans {
            let leafDescriptors = fullSpanLeafDescriptors(
                for: span,
                in: turn,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs
            )
            if groupedHistoryDescriptorsWouldCollapse(
                leafDescriptors,
                detailedToolTailLimit: detailedToolTailLimit,
                replyPresentation: replyPresentation
            ) {
                return true
            }
        }
        return false
    }
}

extension AgentTranscriptProjectionCounts {
    func adjustingFullTurn(by delta: Int) -> Self {
        .init(
            canonicalVisibleRowCount: canonicalVisibleRowCount + delta,
            defaultPresentedRowCount: defaultPresentedRowCount + delta
        )
    }
}
