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
    static func anchorIsHidden(_ anchor: AgentTranscriptAnchor?, sourceIDs: Set<UUID>) -> Bool {
        switch anchor {
        case let .activity(_, _, id), let .conclusion(_, id): sourceIDs.contains(id)
        default: false
        }
    }

    package struct DisplayMaskResult {
        package let presentation: AgentTranscriptPresentationSnapshot
        package let archivedBlocks: [AgentTranscriptRenderBlock]
        package let blockVisits: Int
        package let rowVisits: Int
        package let anchorVisits: Int
        package var archiveBlockVisits = 0
        package var archiveRowVisits = 0

        package init(
            presentation: AgentTranscriptPresentationSnapshot,
            archivedBlocks: [AgentTranscriptRenderBlock],
            blockVisits: Int,
            rowVisits: Int,
            anchorVisits: Int,
            archiveBlockVisits: Int = 0,
            archiveRowVisits: Int = 0
        ) {
            self.presentation = presentation
            self.archivedBlocks = archivedBlocks
            self.blockVisits = blockVisits
            self.rowVisits = rowVisits
            self.anchorVisits = anchorVisits
            self.archiveBlockVisits = archiveBlockVisits
            self.archiveRowVisits = archiveRowVisits
        }
    }

    /// The existing transform's temporary identity/count contribution, retained only with the
    /// derived display cache. No independently maintained source index or history revision.
    package struct DisplayMaskRegion {
        package let blocks: [AgentTranscriptRenderBlock]
        package let removedRowIDs: Set<UUID>
        package let blockIDs: Set<String>
        package let originalTurnIDs: Set<UUID>
        package let retainedTurnIDs: Set<UUID>
        package let changed: Bool
        package let presentedRowCount: Int
        package let blockVisits: Int
        package let rowVisits: Int

        package init(
            blocks: [AgentTranscriptRenderBlock],
            removedRowIDs: Set<UUID>,
            blockIDs: Set<String>,
            originalTurnIDs: Set<UUID>,
            retainedTurnIDs: Set<UUID>,
            changed: Bool,
            presentedRowCount: Int,
            blockVisits: Int,
            rowVisits: Int
        ) {
            self.blocks = blocks
            self.removedRowIDs = removedRowIDs
            self.blockIDs = blockIDs
            self.originalTurnIDs = originalTurnIDs
            self.retainedTurnIDs = retainedTurnIDs
            self.changed = changed
            self.presentedRowCount = presentedRowCount
            self.blockVisits = blockVisits
            self.rowVisits = rowVisits
        }
    }

    package static func maskArchiveForLocalDisplay(
        _ archive: AgentArchivedTranscriptSnapshot, hiddenSourceIDs: Set<UUID>
    ) -> DisplayMaskRegion {
        maskDisplayRegion(archive.blocks, rowAnchorIndex: archive.rowAnchorIndex, hiddenSourceIDs: hiddenSourceIDs)
    }

    static func maskDisplayRegion(
        _ blocks: [AgentTranscriptRenderBlock], rowAnchorIndex: [UUID: AgentTranscriptAnchor], hiddenSourceIDs: Set<UUID>
    ) -> DisplayMaskRegion {
        let context = AgentTranscriptProjectionBuildContext()
        var blockVisits = 0
        var rowVisits = 0
        var removedRowIDs = Set<UUID>()
        var mutations = 0
        var blockIDs = Set<String>()
        var originalTurnIDs = Set<UUID>()
        var retainedTurnIDs = Set<UUID>()
        var presentedRowCount = 0
        func hideRow(_ row: AgentChatItem) -> Bool {
            hiddenSourceIDs.contains(row.id) || anchorIsHidden(rowAnchorIndex[row.id], sourceIDs: hiddenSourceIDs)
        }
        func masked(_ blocks: [AgentTranscriptRenderBlock], topLevel: Bool = false) -> [AgentTranscriptRenderBlock] {
            let initialMutations = mutations
            let result = blocks.compactMap { block -> AgentTranscriptRenderBlock? in
                let before = mutations
                blockVisits += 1
                originalTurnIDs.insert(block.turnID)
                let rows = block.rows.filter { row in
                    rowVisits += 1
                    let hidden = hideRow(row) || (block.kind == .conclusion && anchorIsHidden(block.primaryAnchor, sourceIDs: hiddenSourceIDs))
                    if hidden {
                        mutations += 1
                        removedRowIDs.insert(row.id)
                    }
                    return !hidden
                }
                var grouped = block.groupedHistory
                var inputs = block.displaySummaryInputs
                if let history = grouped {
                    if !history.sections.isEmpty {
                        let childStart = mutations
                        let children = masked(history.sections.flatMap(\.childBlocks))
                        let childrenChanged = mutations != childStart
                        let priorInputCount = inputs.count
                        inputs = inputs.filter { input in
                            !input.rows.contains { row in
                                rowVisits += 1
                                return hiddenSourceIDs.contains(row.id)
                            }
                        }
                        let prefixChanged = inputs.count != priorInputCount
                        if prefixChanged {
                            mutations += 1
                        }
                        if childrenChanged || prefixChanged {
                            guard !children.isEmpty else { return nil }
                            let childInputs = children.map(displaySummaryInput)
                            grouped = .init(
                                summary: displaySummary(for: inputs + childInputs, preservingTools: history.summary, countedInputs: childInputs),
                                sections: childrenChanged
                                    ? groupedHistorySections(for: children, spanID: block.spanID ?? block.turnID, context: context)
                                    : history.sections
                            )
                        }
                    } else if !inputs.isEmpty {
                        var changed = false
                        inputs = inputs.compactMap { input in
                            let surviving = input.rows.filter { row in
                                rowVisits += 1
                                return !hiddenSourceIDs.contains(row.id)
                            }
                            let ids = input.activityIDs.filter { !hiddenSourceIDs.contains($0) }
                            changed = changed || surviving.count != input.rows.count || ids.count != input.activityIDs.count
                            guard !surviving.isEmpty || !ids.isEmpty else { return nil }
                            return .init(
                                blockID: input.blockID,
                                kind: input.kind,
                                primaryAnchor: input.primaryAnchor,
                                anchorActivityID: input.anchorActivityID.flatMap { hiddenSourceIDs.contains($0) ? nil : $0 } ?? ids.first,
                                activityIDs: ids,
                                rows: surviving
                            )
                        }
                        if changed {
                            mutations += 1
                        }
                        guard !inputs.isEmpty else { return nil }
                        if changed {
                            grouped = .init(summary: displaySummary(for: inputs, preservingTools: history.summary), sections: [])
                        }
                    }
                }
                let ids = block.activityIDs.filter { !hiddenSourceIDs.contains($0) }
                if ids.count != block.activityIDs.count {
                    mutations += 1
                }
                func retain(_ result: AgentTranscriptRenderBlock) -> AgentTranscriptRenderBlock {
                    retainedTurnIDs.insert(result.turnID)
                    if topLevel {
                        blockIDs.insert(result.id)
                        // presentedItemCount reads only the already visited block and rows.count.
                        presentedRowCount += presentedItemCount(for: result)
                    }
                    return result
                }
                guard mutations != before else { return retain(block) }
                if block.groupedHistory == nil, block.collapsedHistoryRange == nil, rows.isEmpty {
                    return nil
                }
                // A hidden first anchor cannot hide visible siblings. Prefer a surviving source row.
                let anchorID = block.anchorActivityID.flatMap { hiddenSourceIDs.contains($0) ? nil : $0 } ?? ids.first
                let primary = anchorIsHidden(block.primaryAnchor, sourceIDs: hiddenSourceIDs)
                    ? anchorID.flatMap { rowAnchorIndex[$0] } ?? rows.first.flatMap { rowAnchorIndex[$0.id] }
                    : block.primaryAnchor
                let summary = block.clusterSummary == nil ? nil : clusterSummary(for: rows, context: context)
                var result = AgentTranscriptRenderBlock(
                    id: block.id, kind: block.kind, turnID: block.turnID, spanID: block.spanID,
                    retentionTier: block.retentionTier, rows: rows, isArchived: block.isArchived,
                    primaryAnchor: primary, anchorActivityID: anchorID, activityIDs: ids,
                    clusterSummary: summary, groupedHistory: grouped, collapsedHistoryRange: block.collapsedHistoryRange,
                    defaultPresentation: block.defaultPresentation
                )
                result.displaySummaryInputs = inputs
                return retain(result)
            }
            return mutations == initialMutations ? blocks : result
        }
        let result = masked(blocks, topLevel: true)
        return .init(
            blocks: result, removedRowIDs: removedRowIDs, blockIDs: blockIDs,
            originalTurnIDs: originalTurnIDs, retainedTurnIDs: retainedTurnIDs, changed: mutations != 0,
            presentedRowCount: presentedRowCount, blockVisits: blockVisits, rowVisits: rowVisits
        )
    }

    /// Pure local-UI transform. Never installed in a canonical/session projection or used by Read.
    package static func maskForLocalDisplay(
        _ base: AgentTranscriptPresentationSnapshot,
        archivedBlocks: [AgentTranscriptRenderBlock],
        hiddenSourceIDs: Set<UUID>,
        reusableArchive: DisplayMaskRegion? = nil
    ) -> DisplayMaskResult {
        guard !hiddenSourceIDs.isEmpty else {
            return .init(presentation: base, archivedBlocks: archivedBlocks, blockVisits: 0, rowVisits: 0, anchorVisits: 0)
        }
        let visible = maskDisplayRegion(base.visibleBlocks, rowAnchorIndex: base.rowAnchorIndex, hiddenSourceIDs: hiddenSourceIDs)
        let working = maskDisplayRegion(base.workingBlocks, rowAnchorIndex: base.rowAnchorIndex, hiddenSourceIDs: hiddenSourceIDs)
        let archive = reusableArchive ?? maskDisplayRegion(archivedBlocks, rowAnchorIndex: base.rowAnchorIndex, hiddenSourceIDs: hiddenSourceIDs)
        let archiveBlocksVisited = reusableArchive == nil ? archive.blockVisits : 0
        let archiveRowsVisited = reusableArchive == nil ? archive.rowVisits : 0
        var rowVisits = visible.rowVisits + working.rowVisits + archiveRowsVisited
        var anchorVisits = 0
        func removed(_ id: UUID) -> Bool {
            hiddenSourceIDs.contains(id) || visible.removedRowIDs.contains(id)
                || working.removedRowIDs.contains(id) || archive.removedRowIDs.contains(id)
        }
        func rows(_ input: [AgentChatItem]) -> [AgentChatItem] {
            var changed = false
            let result = input.filter { row in
                rowVisits += 1
                let hide = removed(row.id) || anchorIsHidden(base.rowAnchorIndex[row.id], sourceIDs: hiddenSourceIDs)
                changed = changed || hide
                return !hide
            }
            return changed ? result : input
        }
        let visibleRows = rows(base.visibleRows)
        let workingRows = rows(base.workingRows)
        let blockVisits = visible.blockVisits + working.blockVisits + archiveBlocksVisited
        guard visible.changed || working.changed || archive.changed
            || visibleRows.count != base.visibleRows.count || workingRows.count != base.workingRows.count
        else {
            return .init(
                presentation: base, archivedBlocks: archive.blocks, blockVisits: blockVisits, rowVisits: rowVisits, anchorVisits: 0,
                archiveBlockVisits: archiveBlocksVisited, archiveRowVisits: archiveRowsVisited
            )
        }
        let rowAnchors = base.rowAnchorIndex.filter { id, anchor in
            anchorVisits += 1
            return !removed(id) && !anchorIsHidden(anchor, sourceIDs: hiddenSourceIDs)
        }
        let blockAnchors = base.anchorBlockIndex.filter { anchor, block in
            anchorVisits += 1
            // Reuse the archive's already-computed contribution: no archive-containing union/map.
            return (visible.blockIDs.contains(block) || working.blockIDs.contains(block) || archive.blockIDs.contains(block)) && !anchorIsHidden(anchor, sourceIDs: hiddenSourceIDs)
        }
        let old = base.metadata
        func retained(_ id: UUID?) -> UUID? {
            id.flatMap { removed($0) ? nil : $0 }
        }
        func lostTurn(_ target: UUID) -> Bool {
            let wasMaterialized = visible.originalTurnIDs.contains(target) || working.originalTurnIDs.contains(target) || archive.originalTurnIDs.contains(target)
            let survives = visible.retainedTurnIDs.contains(target) || working.retainedTurnIDs.contains(target) || archive.retainedTurnIDs.contains(target)
            return wasMaterialized && !survives
        }
        let metadata = AgentTranscriptPresentationMetadata(
            latestUserMessageID: retained(old.latestUserMessageID),
            latestTurnID: old.latestTurnID.flatMap { lostTurn($0) ? visible.blocks.last?.turnID : $0 },
            dynamicSummaryLockTargetTurnID: old.dynamicSummaryLockTargetTurnID.flatMap { lostTurn($0) ? nil : $0 },
            recentAssistantItemIDs: old.recentAssistantItemIDs.filter { !removed($0) },
            activeContextBuilderCallItemID: retained(old.activeContextBuilderCallItemID),
            activeContextBuilderResultItemID: retained(old.activeContextBuilderResultItemID), mostRecentEditItemID: retained(old.mostRecentEditItemID)
        )
        let presentation = AgentTranscriptPresentationSnapshot(
            tabID: base.tabID, revision: base.revision, visibleBlocks: visible.blocks, workingBlocks: working.blocks,
            visibleRows: visibleRows, workingRows: workingRows, rowAnchorIndex: rowAnchors, anchorBlockIndex: blockAnchors,
            archivedHistoryState: archive.changed
                ? .init(hasArchivedHistory: !archive.blocks.isEmpty, presentedRowCount: archive.presentedRowCount, blockCount: archive.blocks.count)
                : base.archivedHistoryState,
            isCompressedHistoryRevealed: base.isCompressedHistoryRevealed, isTranscriptWindowExpanded: base.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: base.isWindowCappedWhileActive, bindingsHydrated: base.bindingsHydrated,
            hydratedPersistentBinding: base.hydratedPersistentBinding, hydratedBindingTransitionGeneration: base.hydratedBindingTransitionGeneration,
            performanceSnapshot: base.performanceSnapshot, metadata: metadata,
            rawToolResultPayloadRenderRevisionByItemID: base.rawToolResultPayloadRenderRevisionByItemID
        )
        return .init(
            presentation: presentation, archivedBlocks: archive.blocks, blockVisits: blockVisits, rowVisits: rowVisits, anchorVisits: anchorVisits,
            archiveBlockVisits: archiveBlocksVisited, archiveRowVisits: archiveRowsVisited
        )
    }

    static func displaySummary(
        for inputs: [AgentTranscriptDisplaySummaryInput], preservingTools original: AgentTranscriptGroupedHistorySummary,
        countedInputs: [AgentTranscriptDisplaySummaryInput]? = nil
    ) -> AgentTranscriptGroupedHistorySummary {
        let rows = inputs.flatMap(\.rows)
        let narration = rows.last(where: { $0.hasAssistantBody })?.narration
            ?? (rows.contains(where: \.hasAssistantBody) ? nil : rows.last(where: { $0.kind == .thinking })?.narration)
        let toolSummary = original.toolSummary.map { tool in
            let value = AgentTranscriptClusterSummary(
                toolCount: tool.toolCount, toolNames: tool.toolNames, toolNameCounts: tool.toolNameCounts, toolGroups: tool.toolGroups,
                keyPaths: tool.keyPaths, containsRunningWork: tool.containsRunningWork, containsFailure: tool.containsFailure,
                containsWarning: tool.containsWarning, shortNarration: narration
            )
            return AgentTranscriptClusterSummary(
                toolCount: value.toolCount, toolNames: value.toolNames, toolNameCounts: value.toolNameCounts, toolGroups: value.toolGroups,
                keyPaths: value.keyPaths, containsRunningWork: value.containsRunningWork, containsFailure: value.containsFailure,
                containsWarning: value.containsWarning, shortNarration: narration,
                collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(for: value, fallbackCount: value.toolCount)
            )
        }
        // With zero tools the existing cluster builder still emits narration metadata for any rows.
        let narrationSummary = toolSummary ?? (rows.isEmpty ? nil : AgentTranscriptClusterSummary(
            toolCount: 0, toolNames: [], keyPaths: [], containsRunningWork: false, containsFailure: false,
            containsWarning: false, shortNarration: narration
        ))
        let countedRows = countedInputs?.flatMap(\.rows) ?? rows
        let summary = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: original.hiddenToolCardCount,
            hiddenAssistantCount: countedRows.count(where: \.hasAssistantBody),
            hiddenProgressCount: countedRows.count(where: { $0.kind == .thinking }),
            hiddenNoteCount: countedRows.count(where: { $0.kind == .system || $0.kind == .error }),
            toolSummary: narrationSummary
        )
        return .init(
            hiddenToolCardCount: summary.hiddenToolCardCount,
            hiddenAssistantCount: summary.hiddenAssistantCount,
            hiddenProgressCount: summary.hiddenProgressCount,
            hiddenNoteCount: summary.hiddenNoteCount,
            toolSummary: summary.toolSummary,
            collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(summary: summary)
        )
    }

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
        context: AgentToolResultProcessingContext? = nil,
        excludingQuiet: Bool = false
    ) -> AgentTranscriptProjection {
        buildWithCaches(
            from: transcript,
            protection: protection,
            turnCaches: [:],
            context: context,
            excludingQuiet: excludingQuiet
        ).projection
    }

    package static func buildWithCaches(
        from transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        context: AgentToolResultProcessingContext? = nil,
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false,
        onReplyClassification: ((UUID) -> Void)? = nil
    ) -> AgentTranscriptProjectionBuildResult {
        buildProjection(
            from: transcript,
            protection: protection,
            reusablePrefix: nil,
            turnCaches: turnCaches,
            processingContext: context,
            excludingQuiet: excludingQuiet,
            replyPresentation: replyPresentation,
            onReplyClassification: onReplyClassification
        )
    }

    package struct FinalFullTurnProjectionUpdateResult {
        package let baseProjection: AgentTranscriptProjection
        package let workingProjection: AgentTranscriptProjection
        package let updatedTurnCaches: [UUID: AgentTranscriptTurnProjectionCache]
    }

    /// O(1) incremental projection update when only the final `.full` turn mutated without
    /// changing its standalone tool count (so preceding turns' detailed tool tail limits and
    /// all archived blocks/rows are mathematically invariant).
    package static func buildUpdatingFinalFullTurn(
        from transcript: AgentTranscript,
        previousTranscript: AgentTranscript,
        previousBaseProjection: AgentTranscriptProjection,
        previousWorkingProjection: AgentTranscriptProjection,
        previousProtection: AgentTranscriptProjectionProtection,
        protection: AgentTranscriptProjectionProtection,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        context: AgentToolResultProcessingContext? = nil,
        excludingQuiet: Bool = true,
        replyPresentation: Bool = true
    ) -> FinalFullTurnProjectionUpdateResult? {
        guard protection == previousProtection,
              transcript.turns.count == previousTranscript.turns.count,
              !transcript.turns.isEmpty,
              let canonicalPreviousFinal = previousTranscript.turns.last,
              let canonicalCurrentFinal = transcript.turns.last,
              canonicalPreviousFinal.id == canonicalCurrentFinal.id,
              canonicalPreviousFinal.retentionTier == .full,
              canonicalCurrentFinal.retentionTier == .full
        else {
            return nil
        }
        let previousFinal = excludingQuiet
            ? AgentTranscriptIO.quietLocalProjectionTurn(canonicalPreviousFinal)
            : canonicalPreviousFinal
        let currentFinal = excludingQuiet
            ? AgentTranscriptIO.quietLocalProjectionTurn(canonicalCurrentFinal)
            : canonicalCurrentFinal
        guard previousFinal.retentionTier == .full,
              currentFinal.retentionTier == .full,
              standaloneToolBlockCount(for: previousFinal, excludingQuiet: excludingQuiet)
              == standaloneToolBlockCount(for: currentFinal, excludingQuiet: excludingQuiet),
              normalizedFrozenDetailedToolTailLimit(for: previousFinal, excludingQuiet: excludingQuiet)
              == normalizedFrozenDetailedToolTailLimit(for: currentFinal, excludingQuiet: excludingQuiet)
        else {
            return nil
        }

        let buildContext = AgentTranscriptProjectionBuildContext(
            processingContext: context ?? AgentToolResultProcessingContext(),
            excludingQuiet: excludingQuiet,
            replyPresentation: replyPresentation
        )
        let tailLimits = detailedToolTailLimits(for: transcript, excludingQuiet: excludingQuiet)
        let finalTailLimit = tailLimits[currentFinal.id] ?? 0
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
                    excludingQuiet: excludingQuiet,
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
        previousExcludingQuiet: Bool = false,
        previousReplyPresentation: Bool = false,
        protection: AgentTranscriptProjectionProtection = .none,
        reusableFrozenPrefixTurnCount: Int,
        validatedEqualPrefixTurnCount: Int = 0,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache] = [:],
        context: AgentToolResultProcessingContext? = nil,
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false
    ) -> AgentTranscriptProjectionBuildResult? {
        guard reusableFrozenPrefixTurnCount > 0,
              protection == previousProtection,
              excludingQuiet == previousExcludingQuiet,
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
                excludingQuiet: previousExcludingQuiet,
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
            excludingQuiet: excludingQuiet,
            replyPresentation: replyPresentation
        )
    }

    static func buildProjection(
        from transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection,
        reusablePrefix: ReusableProjectionPrefix?,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        processingContext: AgentToolResultProcessingContext? = nil,
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false,
        onReplyClassification: ((UUID) -> Void)? = nil
    ) -> AgentTranscriptProjectionBuildResult {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
        #endif
        let context = AgentTranscriptProjectionBuildContext(processingContext: processingContext ?? AgentToolResultProcessingContext(), excludingQuiet: excludingQuiet, replyPresentation: replyPresentation)
        let detailedToolTailLimits = detailedToolTailLimits(for: transcript, excludingQuiet: excludingQuiet)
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

        for canonicalTurn in transcript.turns.dropFirst(reusablePrefix?.turnCount ?? 0) {
            let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(canonicalTurn) : canonicalTurn
            if let cachedProjection = cachedProjection(
                for: turn,
                protectedTurnID: protectedTurnID,
                turnCaches: updatedTurnCaches,
                excludingQuiet: excludingQuiet,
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
                    token: validationToken(for: turn, excludingQuiet: excludingQuiet, replyPresentation: replyPresentation, effectiveTailLimit: detailedToolTailLimits[turn.id] ?? 0),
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
            if UserDefaults.standard.bool(forKey: "enableCodexDebugLogging") {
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
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false
    ) -> [UUID: AgentTranscriptTurnProjectionCache] {
        let transcriptTurnIDs = Set(transcript.turns.map(\.id))
        let protectedTurnID = protection.protectedTurnID
        let tailLimits = detailedToolTailLimits(for: transcript, excludingQuiet: excludingQuiet)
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
                token: validationToken(for: turn, excludingQuiet: excludingQuiet, replyPresentation: replyPresentation, effectiveTailLimit: tailLimits[turn.id] ?? 0),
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

    package static func projectionCounts(for transcript: AgentTranscript) -> AgentTranscriptProjectionCounts {
        let detailedToolTailLimits = detailedToolTailLimits(for: transcript)
        var workingVisibleRowCount = 0
        var archivedVisibleRowCount = 0
        for turn in transcript.turns {
            let visibleRowCount: Int = switch turn.retentionTier {
            case .full:
                fullTurnVisibleRowCount(
                    for: turn,
                    detailedToolTailLimit: detailedToolTailLimits[turn.id] ?? 0
                )
            case .condensed, .summary:
                compactTierCount(for: turn, countingRows: true)
            case .archived:
                compactedVisibleRowCount(for: turn)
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
        tailTurnLimit: Int = 40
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
        excludingQuiet: Bool,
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
        for canonicalTurn in suffixTurns {
            let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(canonicalTurn) : canonicalTurn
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

    package static func validationToken(for turn: AgentTranscriptTurn, excludingQuiet: Bool = false, replyPresentation: Bool = false, effectiveTailLimit: Int? = nil) -> AgentTranscriptTurnProjectionCache.ValidationToken {
        let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(turn) : turn
        return .init(
            turnID: turn.id,
            request: turn.request,
            retentionTier: turn.retentionTier,
            isCompleted: turn.isCompleted,
            responseSpanCount: turn.responseSpans.count,
            activityCount: turn.responseSpans.reduce(0) { $0 + $1.activities.count },
            conclusionActivityID: turn.conclusionActivityID,
            frozenDetailedToolTailLimit: turn.frozenDetailedToolTailLimit,
            quietLocal: turn.quietLocal,
            excludingQuiet: excludingQuiet,
            replyPresentation: replyPresentation,
            activityRevisions: replyPresentation ? turn.responseSpans.map(\.activityRevision) : [],
            effectiveTailLimit: replyPresentation ? effectiveTailLimit : nil,
            presentationSummary: replyPresentation ? turn.summary : nil,
            presentationCompletedAt: replyPresentation ? turn.completedAt : nil,
            presentationLastActivityAt: replyPresentation ? turn.lastActivityAt : nil,
            presentationStartedAt: replyPresentation ? turn.startedAt : nil,
            presentationSpanSummaries: replyPresentation ? turn.responseSpans.map { span in
                excludingQuiet && turn.quietLocal != nil ? span.quietLocal?.collapsedSummary : span.collapsedSummary
            } : []
        )
    }

    static func cachedProjection(
        for turn: AgentTranscriptTurn,
        protectedTurnID: UUID?,
        turnCaches: [UUID: AgentTranscriptTurnProjectionCache],
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false,
        effectiveTailLimit: Int? = nil
    ) -> AgentTranscriptTurnProjectionCache? {
        guard turn.isCompleted,
              turn.id != protectedTurnID,
              let cachedProjection = turnCaches[turn.id],
              cachedProjection.token == validationToken(for: turn, excludingQuiet: excludingQuiet, replyPresentation: replyPresentation, effectiveTailLimit: effectiveTailLimit)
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

    static func replyPresentationInfo(in turn: AgentTranscriptTurn, excludingQuiet: Bool, detailedToolTailLimit: Int) -> (ids: [UUID: Set<UUID>], buckets: [UUID: Int], toolSlots: [UUID: Int], ordinals: [UUID: Int], orderedBySpan: [UUID: [AgentTranscriptActivity]]) {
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
                let descriptors = fullSpanLeafDescriptors(for: span, in: turn, emittedConclusionActivityIDs: &emitted, excludingQuiet: excludingQuiet, preorderedActivities: activities)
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
            guard !(excludingQuiet && turn.quietLocal != nil && activity.quietCheckInWakeID != nil) else { continue }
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
        excludingQuiet: Bool = false,
        replyPresentation: Bool = false
    ) -> Bool {
        let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(turn) : turn
        guard turn.retentionTier == .full else { return false }
        var emittedConclusionActivityIDs = Set<UUID>()
        for span in turn.responseSpans {
            let leafDescriptors = fullSpanLeafDescriptors(
                for: span,
                in: turn,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs, excludingQuiet: excludingQuiet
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
