import CryptoKit
import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

extension AgentTranscriptProjectionBuilder {
    static let globalDetailedToolTailLimit = 8
    static let fullTurnDetailedActivityThreshold = 5
    static let boostedDetailedToolActivityThreshold = 10
    static let detailedToolTailBoostToolNames: Set<String> = ["apply_edits", "apply_patch", "bash"]

    enum ActivityRenderClass {
        case conclusion
        case standaloneAssistant
        case standaloneTool
        case standaloneNote
    }

    static func requestBlocks(for turn: AgentTranscriptTurn, archived: Bool) -> [AgentTranscriptRenderBlock] {
        guard let request = turn.request else { return [] }
        return [.init(
            id: requestBlockID(request.id), kind: .request, turnID: turn.id,
            retentionTier: turn.retentionTier, rows: [request.toItem()], isArchived: archived,
            primaryAnchor: requestAnchor(for: turn.id)
        )]
    }

    static func conclusionBlock(row: AgentChatItem, turn: AgentTranscriptTurn, archived: Bool) -> AgentTranscriptRenderBlock {
        let activityID = turn.conclusionActivityID ?? row.id
        return .init(
            id: activityBlockID(activityID, fallback: turn.id), kind: .conclusion, turnID: turn.id,
            retentionTier: turn.retentionTier, rows: [row], isArchived: archived,
            primaryAnchor: conclusionAnchor(for: activityID, turnID: turn.id),
            anchorActivityID: activityID, activityIDs: [activityID]
        )
    }

    static func preparedSpanLeafBlocks(
        for span: AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext,
        emittedConclusionActivityIDs: inout Set<UUID>,
        replyIDs: Set<UUID>?,
        repliesPreclassified: Bool,
        preorderedActivities: [AgentTranscriptActivity]?
    ) -> [AgentTranscriptRenderBlock] {
        context.spanReplyIDs = replyIDs ?? []
        context.spanReplyIndices.removeAll(keepingCapacity: true)
        context.spanConclusionCuts.removeAll(keepingCapacity: true)
        return fullSpanLeafBlocks(
            for: span, in: turn, archived: archived, context: context,
            emittedConclusionActivityIDs: &emittedConclusionActivityIDs,
            repliesPreclassified: repliesPreclassified, preorderedActivities: preorderedActivities
        )
    }

    static func fullBlocks(
        for turn: AgentTranscriptTurn,
        archived: Bool,
        detailedToolTailLimit: Int,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        var blocks = requestBlocks(for: turn, archived: archived)
        var emittedConclusionActivityIDs = Set<UUID>()
        context.replyState = turn.request == nil ? .inactive : .awaitingReply
        let replyInfo = context.replyPresentation && turn.responseSpans.count > 1
            ? replyPresentationInfo(in: turn, excludingQuiet: context.excludingQuiet, detailedToolTailLimit: detailedToolTailLimit) : nil
        let repliesBySpan = replyInfo?.ids
        context.activityReplyBuckets = replyInfo?.buckets ?? [:]
        context.activityToolSlots = replyInfo?.toolSlots ?? [:]
        for span in turn.responseSpans {
            let leafBlocks = preparedSpanLeafBlocks(
                for: span, in: turn, archived: archived, context: context,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs,
                replyIDs: repliesBySpan?[span.id], repliesPreclassified: repliesBySpan != nil,
                preorderedActivities: replyInfo?.orderedBySpan[span.id]
            )
            blocks.append(contentsOf: collapseOlderHistory(
                in: leafBlocks,
                span: span,
                turn: turn,
                spanID: span.id,
                archived: archived,
                detailedToolTailLimit: detailedToolTailLimit,
                context: context
            ))
        }
        if repliesBySpan != nil {
            // Spans may be interleaved; place their rendered blocks in activity order.
            let ordinals = replyInfo?.ordinals ?? [:]
            let requestCount = turn.request == nil ? 0 : 1
            var ranked: [(index: Int, block: AgentTranscriptRenderBlock, ordinal: Int)] = []
            for (index, block) in blocks.dropFirst(requestCount).enumerated() {
                let ordinal = block.activityIDs.compactMap { ordinals[$0] }.min() ?? Int.max
                ranked.append((index, block, ordinal))
            }
            ranked.sort { lhs, rhs in
                lhs.ordinal == rhs.ordinal ? lhs.index < rhs.index : lhs.ordinal < rhs.ordinal
            }
            blocks = Array(blocks.prefix(requestCount)) + ranked.map(\.block)
        }
        if emittedConclusionActivityIDs.isEmpty,
           let conclusionRow = conclusionRow(for: turn)
        {
            blocks.append(conclusionBlock(row: conclusionRow, turn: turn, archived: archived))
        }
        return blocks
    }

    static func compactTierBlocks(
        for turn: AgentTranscriptTurn,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        var blocks = requestBlocks(for: turn, archived: archived)
        // Recovery diagnostics sit directly after the request — the notice precedes the
        // turn's summarized work — matching compactedRows, compactedBlocks, and history.
        blocks.append(contentsOf: recoveryDiagnosticBlocks(for: turn, archived: archived))
        let fixedHeaderCount = blocks.count
        let replyInfo = context.replyPresentation
            ? replyPresentationInfo(in: turn, excludingQuiet: context.excludingQuiet, detailedToolTailLimit: 0) : nil
        context.activityReplyBuckets = replyInfo?.buckets ?? [:]
        context.activityToolSlots = replyInfo?.toolSlots ?? [:]
        var emittedConclusionActivityIDs = Set<UUID>()
        for canonicalSpan in turn.responseSpans {
            var span = canonicalSpan
            if context.excludingQuiet, turn.quietLocal != nil {
                span.collapsedSummary = span.quietLocal?.collapsedSummary
            }
            if span.activities.isEmpty {
                if let collapsedSummary = span.collapsedSummary {
                    blocks.append(groupedHistoryBlock(
                        for: [],
                        frozenSummary: collapsedSummary,
                        turn: turn,
                        spanID: span.id,
                        archived: archived,
                        context: context
                    ))
                }
                continue
            }
            let leafBlocks = preparedSpanLeafBlocks(
                for: span, in: turn, archived: archived, context: context,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs,
                replyIDs: replyInfo?.ids[span.id], repliesPreclassified: replyInfo != nil,
                preorderedActivities: replyInfo?.orderedBySpan[span.id]
            )
            let contentBlocks = leafBlocks.filter { $0.kind != .conclusion }
            let conclusionBlocks = leafBlocks.filter { $0.kind == .conclusion }
            let buckets = context.activityReplyBuckets.isEmpty ? [] : contentBlocks.map { block in
                block.activityIDs.first.flatMap { context.activityReplyBuckets[$0] } ?? 0
            }
            var breaks = Array(buckets.indices.dropFirst().filter { buckets[$0 - 1] != buckets[$0] })
            breaks.append(contentsOf: context.spanConclusionCuts.map(\.index).filter { $0 > 0 && $0 < contentBlocks.count })
            breaks = Array(Set(breaks)).sorted()
            if replyInfo != nil, !context.spanReplyIndices.isEmpty || !breaks.isEmpty {
                let split = AgentTranscriptReplySplitPlan(leafCount: contentBlocks.count, replyIndices: context.spanReplyIndices, breakIndices: breaks)
                var emittedGroup = false
                for segment in split.segments {
                    switch segment {
                    case let .reply(index):
                        blocks.append(contentBlocks[index])
                    case let .group(range):
                        let children = Array(contentBlocks[range])
                        guard let firstID = children.first?.activityIDs.first else { continue }
                        let groupID = emittedGroup ? "\(groupedHistoryBlockID(turnID: turn.id, spanID: span.id)):\(firstID.uuidString.lowercased())" : nil
                        let frozenSummary = emittedGroup ? nil : span.collapsedSummary
                        emittedGroup = true
                        blocks.append(groupedHistoryBlock(for: children, frozenSummary: frozenSummary, groupID: groupID, turn: turn, spanID: span.id, archived: archived, context: context))
                    }
                }
                if !emittedGroup, let frozenSummary = span.collapsedSummary {
                    blocks.append(groupedHistoryBlock(for: [], frozenSummary: frozenSummary, turn: turn, spanID: span.id, archived: archived, context: context))
                }
            } else if !contentBlocks.isEmpty || (context.replyPresentation && span.collapsedSummary != nil) || (context.excludingQuiet && turn.quietLocal != nil && span.quietLocal != nil && span.collapsedSummary != nil) {
                blocks.append(groupedHistoryBlock(
                    for: contentBlocks,
                    frozenSummary: span.collapsedSummary,
                    turn: turn,
                    spanID: span.id,
                    archived: archived,
                    context: context
                ))
            }
            blocks.append(contentsOf: conclusionBlocks)
        }
        if let replyInfo {
            var ranked: [(index: Int, block: AgentTranscriptRenderBlock, ordinal: Int, phase: Int)] = []
            let conclusionOrdinal = turn.conclusionActivityID.flatMap { replyInfo.ordinals[$0] }
            for (index, block) in blocks.dropFirst(fixedHeaderCount).enumerated() {
                let sourceOrdinal = block.activityIDs.compactMap { replyInfo.ordinals[$0] }.min()
                let summaryOnly = block.kind == .groupedHistory && block.activityIDs.isEmpty
                let ordinal = sourceOrdinal ?? (summaryOnly ? conclusionOrdinal : nil) ?? Int.max
                ranked.append((index, block, ordinal, summaryOnly ? -1 : 0))
            }
            ranked.sort { lhs, rhs in
                if lhs.ordinal != rhs.ordinal { return lhs.ordinal < rhs.ordinal }
                if lhs.phase != rhs.phase { return lhs.phase < rhs.phase }
                return lhs.index < rhs.index
            }
            blocks = Array(blocks.prefix(fixedHeaderCount)) + ranked.map(\.block)
        }
        if emittedConclusionActivityIDs.isEmpty,
           let conclusionRow = conclusionRow(for: turn, preserveFullCondensedText: context.excludingQuiet && turn.quietLocal != nil)
        {
            blocks.append(conclusionBlock(row: conclusionRow, turn: turn, archived: archived))
        }
        return blocks
    }

    static func archivedReplyBlocks(
        for turn: AgentTranscriptTurn,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        var blocks = compactedBlocks(for: turn, archived: archived, excludingQuiet: context.excludingQuiet)
        guard turn.responseSpans.contains(where: { !$0.activities.isEmpty }) else { return blocks }
        let info = replyPresentationInfo(in: turn, excludingQuiet: context.excludingQuiet, detailedToolTailLimit: 0)
        for span in turn.responseSpans {
            let ids = info.ids[span.id] ?? []
            for activity in info.orderedBySpan[span.id] ?? [] where ids.contains(activity.id) && activity.id != turn.conclusionActivityID {
                blocks.append(standaloneBlock(for: activity, renderClass: .standaloneAssistant, turn: turn, spanID: span.id, archived: archived))
            }
        }
        return blocks.enumerated().sorted { lhs, rhs in
            let left = blockSequenceIndex(lhs.element), right = blockSequenceIndex(rhs.element)
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    static func compactedBlocks(for turn: AgentTranscriptTurn, archived: Bool, excludingQuiet: Bool = false) -> [AgentTranscriptRenderBlock] {
        var blocks = requestBlocks(for: turn, archived: archived)
        // Recovery diagnostics precede the summarized work; emit before the summary
        // block so all surfaces agree on request → diagnostics → summary → conclusion.
        blocks.append(contentsOf: recoveryDiagnosticBlocks(for: turn, archived: archived))
        if let summaryRow = middleSummaryRow(for: turn, excludingQuiet: excludingQuiet) {
            blocks.append(.init(
                id: summaryBlockID(summaryRow.id),
                kind: .middleSummary,
                turnID: turn.id,
                retentionTier: turn.retentionTier,
                rows: [summaryRow],
                isArchived: archived,
                primaryAnchor: summaryAnchor(for: turn.id),
                anchorActivityID: summaryRow.id,
                activityIDs: [summaryRow.id]
            ))
        }
        if let conclusionRow = conclusionRow(for: turn) {
            blocks.append(conclusionBlock(row: conclusionRow, turn: turn, archived: archived))
        }
        return blocks
    }

    static func visitProjectionActivities(
        _ activities: [AgentTranscriptActivity],
        in turn: AgentTranscriptTurn,
        excludingQuiet: Bool,
        visit: (AgentTranscriptActivity, ActivityRenderClass) -> Void
    ) {
        #if DEBUG
            AgentTranscriptDebugInstrumentation.emitSummaryTraversal(.init(phase: "projection-descriptors", turnID: turn.id, activityCount: activities.count))
        #endif
        for activity in activities {
            guard !(excludingQuiet && turn.quietLocal != nil && activity.quietCheckInWakeID != nil), !isSuppressedActivity(activity) else { continue }
            visit(activity, classify(activity: activity, in: turn))
        }
    }

    static func classify(activity: AgentTranscriptActivity, in turn: AgentTranscriptTurn) -> ActivityRenderClass {
        if activity.id == turn.conclusionActivityID {
            return .conclusion
        }
        switch activity.itemKind {
        case .assistant, .assistantInline:
            return .standaloneAssistant
        case .toolCall, .toolResult:
            return .standaloneTool
        case .thinking, .system:
            return .standaloneNote
        case .error, .user:
            return .standaloneNote
        }
    }

    static func fullSpanLeafBlocks(
        for span: AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext,
        emittedConclusionActivityIDs: inout Set<UUID>,
        repliesPreclassified: Bool = false,
        preorderedActivities: [AgentTranscriptActivity]? = nil
    ) -> [AgentTranscriptRenderBlock] {
        let orderedActivities = preorderedActivities ?? activitiesInRenderOrder(span.activities)
        var blocks: [AgentTranscriptRenderBlock] = []
        var leafIsCompanion: [Bool] = []
        var standaloneToolActivities: [AgentTranscriptActivity] = []
        var emittedToolExecutionKeys = Set<String>()

        func flushStandaloneToolActivities() {
            guard !standaloneToolActivities.isEmpty else { return }
            let first = standaloneToolActivities[0]
            leafIsCompanion.append(isComputerUseCompanionLeaf(
                firstActivity: first,
                stableExecutionID: first.toolExecution?.stableExecutionID,
                emittedToolExecutionKeys: &emittedToolExecutionKeys
            ))
            blocks.append(standaloneToolBlock(
                for: standaloneToolActivities,
                turn: turn,
                spanID: span.id,
                archived: archived
            ))
            standaloneToolActivities.removeAll(keepingCapacity: true)
        }

        #if DEBUG
            AgentTranscriptDebugInstrumentation.emitSummaryTraversal(.init(phase: "projection-leaves", turnID: turn.id, activityCount: orderedActivities.count))
        #endif
        for activity in orderedActivities {
            guard !(context.excludingQuiet && turn.quietLocal != nil && activity.quietCheckInWakeID != nil) else { continue }
            if isSuppressedActivity(activity) {
                if context.replyPresentation, !repliesPreclassified,
                   activity.itemKind == .toolCall || activity.itemKind == .toolResult
                {
                    _ = context.replyState.consume(activity)
                }
                continue
            }
            if context.replyPresentation, !repliesPreclassified, context.replyState.consume(activity) {
                context.spanReplyIDs.insert(activity.id)
            }
            let renderClass = classify(activity: activity, in: turn)
            if renderClass == .conclusion {
                flushStandaloneToolActivities()
                if emittedConclusionActivityIDs.insert(activity.id).inserted {
                    blocks.append(conclusionBlock(
                        for: activity,
                        turn: turn,
                        spanID: span.id,
                        archived: archived
                    ))
                    leafIsCompanion.append(false)
                }
                continue
            }

            switch renderClass {
            case .standaloneTool:
                if let first = standaloneToolActivities.first,
                   first.toolExecution?.stableExecutionID == activity.toolExecution?.stableExecutionID,
                   context.activityReplyBuckets[first.id] == context.activityReplyBuckets[activity.id]
                {
                    standaloneToolActivities.append(activity)
                } else {
                    flushStandaloneToolActivities()
                    standaloneToolActivities.append(activity)
                }
            case .standaloneAssistant, .standaloneNote:
                flushStandaloneToolActivities()
                blocks.append(standaloneBlock(
                    for: activity,
                    renderClass: renderClass,
                    turn: turn,
                    spanID: span.id,
                    archived: archived
                ))
                leafIsCompanion.append(false)
            case .conclusion:
                break
            }
        }

        flushStandaloneToolActivities()
        return mergeComputerUseCompanionToolBlocks(
            in: blocks,
            leafIsCompanion: leafIsCompanion,
            turn: turn,
            spanID: span.id,
            archived: archived,
            context: context
        )
    }

    static func isDisplaylessAssistant(_ activity: AgentTranscriptActivity) -> Bool {
        guard activity.itemKind == .assistant || activity.itemKind == .assistantInline else { return false }
        return !AgentDisplayableText.hasDisplayableBody(activity.text)
    }

    static func isSuppressedActivity(_ activity: AgentTranscriptActivity) -> Bool {
        isDisplaylessAssistant(activity) || AgentTranscriptToolVisibilityPolicy.shouldSuppressActivity(activity)
    }

    static func collapseOlderHistory(
        in leafBlocks: [AgentTranscriptRenderBlock],
        span: AgentTranscriptProviderResponseSpan,
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool,
        detailedToolTailLimit: Int,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        guard !leafBlocks.isEmpty else { return [] }
        guard let plan = groupedHistoryCollapsePlan(
            in: leafBlocks,
            spanID: spanID,
            detailedToolTailLimit: detailedToolTailLimit,
            toolSlots: context.activityToolSlots
        ) else {
            if context.replyPresentation { return leafBlocks }
            let conclusionBlocks = leafBlocks.filter { $0.kind == .conclusion }
            let contentBlocks = leafBlocks.filter { $0.kind != .conclusion }
            return contentBlocks + conclusionBlocks
        }

        if context.replyPresentation {
            var replyIndices = Array(context.spanReplyIndices.prefix { $0 < plan.collapsedPrefix.count })
            let bufferedCount = plan.bufferedLeadingAssistant == nil ? 0 : 1
            let groupedHasReply = replyIndices.contains { $0 >= bufferedCount }
            let bufferedNarration = turn.request != nil && bufferedCount == 1 && replyIndices.first != 0
            let buckets = context.activityReplyBuckets.isEmpty ? [] : plan.collapsedPrefix.map { block in
                block.activityIDs.first.flatMap { context.activityReplyBuckets[$0] } ?? 0
            }
            var breaks = Array(buckets.indices.dropFirst().filter { buckets[$0 - 1] != buckets[$0] })
            breaks.append(contentsOf: context.spanConclusionCuts.map(\.index).filter { $0 > 0 && $0 < plan.collapsedPrefix.count })
            if bufferedCount == 1, !bufferedNarration, !context.spanConclusionCuts.contains(where: { $0.index == 1 }) {
                breaks.removeAll { $0 == 1 }
            }
            breaks = Array(Set(breaks)).sorted()
            if groupedHasReply || bufferedNarration || !breaks.isEmpty {
                if bufferedCount == 1, !bufferedNarration, replyIndices.first != 0 { replyIndices.insert(0, at: 0) }
                let splitPlan = AgentTranscriptReplySplitPlan(leafCount: plan.collapsedPrefix.count, replyIndices: replyIndices, breakIndices: breaks)
                var emittedGroup = false
                var emittedConclusions = Set<String>()
                var visible: [AgentTranscriptRenderBlock] = []
                func emitConclusions(at index: Int) {
                    for cut in context.spanConclusionCuts where cut.index == index {
                        if emittedConclusions.insert(cut.block.id).inserted { visible.append(cut.block) }
                    }
                }
                for segment in splitPlan.segments {
                    switch segment {
                    case let .reply(index):
                        emitConclusions(at: index)
                        visible.append(plan.collapsedPrefix[index])
                    case let .group(range):
                        emitConclusions(at: range.lowerBound)
                        let children = Array(plan.collapsedPrefix[range])
                        guard let firstID = children.first?.activityIDs.first else { continue }
                        let groupID = emittedGroup
                            ? "\(groupedHistoryBlockID(turnID: turn.id, spanID: spanID)):\(firstID.uuidString.lowercased())"
                            : nil
                        emittedGroup = true
                        let summarySource = bufferedCount == 1 && range.lowerBound == 1 && range.upperBound == plan.collapsedPrefix.count
                            ? plan.collapsedPrefix : nil
                        visible.append(groupedHistoryBlock(
                            for: children,
                            summarySourceBlocks: summarySource,
                            groupID: groupID,
                            turn: turn, spanID: spanID, archived: archived, context: context
                        ))
                    }
                }
                for (index, block) in plan.detailedSuffix.enumerated() {
                    emitConclusions(at: plan.collapsedPrefix.count + index)
                    visible.append(block)
                }
                emitConclusions(at: plan.contentBlocks.count)
                visible.append(contentsOf: plan.conclusionBlocks.filter { !emittedConclusions.contains($0.id) })
                return visible
            }
        }

        var visibleBlocks: [AgentTranscriptRenderBlock] = []
        var emittedConclusions = Set<String>()
        func emitConclusions(at index: Int) {
            guard context.replyPresentation else { return }
            for cut in context.spanConclusionCuts where cut.index == index {
                if emittedConclusions.insert(cut.block.id).inserted { visibleBlocks.append(cut.block) }
            }
        }
        emitConclusions(at: 0)
        if let bufferedLeadingAssistant = plan.bufferedLeadingAssistant {
            visibleBlocks.append(bufferedLeadingAssistant)
        }
        if !plan.groupedPrefix.isEmpty {
            let frozenSummary: AgentTranscriptGroupedHistorySummary? = if !(context.excludingQuiet && turn.quietLocal != nil), let cache = span.fullRenderGroupedHistoryCache,
                                                                          cache.detailedToolTailLimit == detailedToolTailLimit,
                                                                          cache.collapseDigest == plan.collapseDigest,
                                                                          cache.activityRevision == span.activityRevision
            {
                cache.summary
            } else {
                nil
            }
            visibleBlocks.append(groupedHistoryBlock(
                for: plan.groupedPrefix,
                summarySourceBlocks: plan.collapsedPrefix,
                frozenSummary: frozenSummary,
                turn: turn,
                spanID: spanID,
                archived: archived,
                context: context
            ))
        }
        for (index, block) in plan.detailedSuffix.enumerated() {
            emitConclusions(at: plan.collapsedPrefix.count + index)
            visibleBlocks.append(block)
        }
        emitConclusions(at: plan.contentBlocks.count)
        return visibleBlocks + plan.conclusionBlocks.filter { !emittedConclusions.contains($0.id) }
    }

    static func standaloneBlock(
        for activity: AgentTranscriptActivity,
        renderClass: ActivityRenderClass,
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool
    ) -> AgentTranscriptRenderBlock {
        let kind: AgentTranscriptRenderBlockKind = switch renderClass {
        case .standaloneAssistant:
            .standaloneAssistant
        case .standaloneTool:
            .standaloneTool
        case .standaloneNote:
            .standaloneNote
        case .conclusion:
            .standaloneNote
        }
        return .init(
            id: activityBlockID(activity.id, fallback: turn.id),
            kind: kind,
            turnID: turn.id,
            spanID: spanID,
            retentionTier: turn.retentionTier,
            rows: [activity.toItem()],
            isArchived: archived,
            primaryAnchor: semanticAnchor(for: activity.id, in: turn, spanID: spanID),
            anchorActivityID: activity.id,
            activityIDs: [activity.id]
        )
    }

    static func activityClusterBlock(
        for childBlocks: [AgentTranscriptRenderBlock],
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext,
        isComputerUseCompanionRun: Bool = false
    ) -> AgentTranscriptRenderBlock {
        let rows = childBlocks.flatMap(\.rows)
        let allActivityIDs = childBlocks.flatMap(\.activityIDs)
        let anchorActivityID = allActivityIDs.first
        return .init(
            id: activityBlockID(anchorActivityID, fallback: turn.id),
            kind: .activityCluster,
            turnID: turn.id,
            spanID: spanID,
            retentionTier: turn.retentionTier,
            rows: rows,
            isArchived: archived,
            primaryAnchor: childBlocks.first?.primaryAnchor,
            anchorActivityID: anchorActivityID,
            activityIDs: allActivityIDs,
            clusterSummary: clusterSummary(
                for: rows,
                context: context,
                isComputerUseCompanionRun: isComputerUseCompanionRun,
                logicalRowGroups: isComputerUseCompanionRun ? childBlocks.map(\.rows) : nil
            ),
            defaultPresentation: .collapsed
        )
    }

    static func standaloneToolBlock(
        for activities: [AgentTranscriptActivity],
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool
    ) -> AgentTranscriptRenderBlock {
        let rows = activities.map { $0.toItem() }
        let anchorActivityID = activities.first?.id
        return .init(
            id: activityBlockID(anchorActivityID, fallback: turn.id),
            kind: .standaloneTool,
            turnID: turn.id,
            spanID: spanID,
            retentionTier: turn.retentionTier,
            rows: rows,
            isArchived: archived,
            primaryAnchor: anchorActivityID.map { semanticAnchor(for: $0, in: turn, spanID: spanID) },
            anchorActivityID: anchorActivityID,
            activityIDs: activities.map(\.id)
        )
    }

    static func groupedHistoryBlock(
        for childBlocks: [AgentTranscriptRenderBlock],
        summarySourceBlocks: [AgentTranscriptRenderBlock]? = nil,
        frozenSummary: AgentTranscriptGroupedHistorySummary? = nil,
        groupID: String? = nil,
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext
    ) -> AgentTranscriptRenderBlock {
        let allActivityIDs = childBlocks.flatMap(\.activityIDs)
        let summaryBlocks = summarySourceBlocks ?? childBlocks
        let presentationSummary = frozenSummary.map(sanitizedGroupedHistorySummaryForPresentation)
        var block = AgentTranscriptRenderBlock(
            id: groupID ?? groupedHistoryBlockID(turnID: turn.id, spanID: spanID),
            kind: .groupedHistory,
            turnID: turn.id,
            spanID: spanID,
            retentionTier: turn.retentionTier,
            rows: [],
            isArchived: archived,
            primaryAnchor: groupID == nil ? groupedHistoryAnchor(for: turn.id, spanID: spanID) : childBlocks.first?.primaryAnchor,
            anchorActivityID: allActivityIDs.first,
            activityIDs: allActivityIDs,
            groupedHistory: .init(
                summary: presentationSummary ?? groupedHistorySummary(
                    for: childBlocks,
                    summarySourceBlocks: summaryBlocks,
                    context: context
                ),
                sections: turn.retentionTier == .full
                    ? groupedHistorySections(
                        for: childBlocks,
                        spanID: spanID,
                        context: context
                    )
                    : []
            ),
            defaultPresentation: .collapsed
        )
        // Full sections already own their children. Only a buffered leading source, excluded
        // from those sections but included in the frozen summary, needs the lightweight helper.
        let summaryOnlyPrefix = summaryBlocks.prefix(max(0, summaryBlocks.count - childBlocks.count))
        block.displaySummaryInputs = (turn.retentionTier == .full ? Array(summaryOnlyPrefix) : childBlocks)
            .map(displaySummaryInput)

        return block
    }

    static func displaySummaryInput(_ child: AgentTranscriptRenderBlock) -> AgentTranscriptDisplaySummaryInput {
        .init(
            blockID: child.id, kind: child.kind, primaryAnchor: child.primaryAnchor,
            anchorActivityID: child.anchorActivityID, activityIDs: child.activityIDs,
            rows: child.rows.map { row in
                let assistant = row.hasDisplayableAssistantBody
                let thinking = row.kind == .thinking
                return .init(
                    id: row.id,
                    kind: row.kind,
                    hasAssistantBody: assistant,
                    narration: assistant || thinking ? ownedDisplayNarration(row.text) : nil
                )
            }
        )
    }

    static func conclusionBlock(
        for activity: AgentTranscriptActivity,
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool
    ) -> AgentTranscriptRenderBlock {
        .init(
            id: activityBlockID(activity.id, fallback: turn.id),
            kind: .conclusion,
            turnID: turn.id,
            spanID: spanID,
            retentionTier: turn.retentionTier,
            rows: [activity.toItem(isStreaming: false)],
            isArchived: archived,
            primaryAnchor: conclusionAnchor(for: activity.id, turnID: turn.id),
            anchorActivityID: activity.id,
            activityIDs: [activity.id]
        )
    }

    static func sanitizedGroupedHistorySummaryForPresentation(
        _ summary: AgentTranscriptGroupedHistorySummary
    ) -> AgentTranscriptGroupedHistorySummary {
        let placeholderSanitized = placeholderSanitizedGroupedHistorySummaryForPresentation(summary)
        return retaxedAgentControlGroupedHistorySummaryForPresentation(placeholderSanitized)
    }

    static func placeholderSanitizedGroupedHistorySummaryForPresentation(
        _ summary: AgentTranscriptGroupedHistorySummary
    ) -> AgentTranscriptGroupedHistorySummary {
        guard let toolSummary = summary.toolSummary,
              !toolSummary.containsFailure,
              !toolSummary.containsWarning
        else {
            return summary
        }
        let placeholderNames = Set(toolSummary.toolNames.filter(AgentTranscriptToolVisibilityPolicy.isPlaceholderToolName))
        let placeholderCount = toolSummary.toolNameCounts.reduce(0) { partial, entry in
            AgentTranscriptToolVisibilityPolicy.isPlaceholderToolName(entry.key) ? partial + entry.value : partial
        }
        guard !placeholderNames.isEmpty || placeholderCount > 0 else { return summary }
        let filteredNames = toolSummary.toolNames.filter { !AgentTranscriptToolVisibilityPolicy.isPlaceholderToolName($0) }
        let filteredCounts = toolSummary.toolNameCounts.filter { !AgentTranscriptToolVisibilityPolicy.isPlaceholderToolName($0.key) }
        let remainingToolCount = max(0, toolSummary.toolCount - max(placeholderCount, placeholderNames.count))
        let filteredToolSummary: AgentTranscriptClusterSummary? = remainingToolCount > 0 || toolSummary.shortNarration != nil
            ? AgentTranscriptClusterSummary(
                toolCount: remainingToolCount,
                toolNames: filteredNames,
                toolNameCounts: filteredCounts,
                toolGroups: ClusterToolCategory.buildGroups(
                    toolNames: filteredCounts.isEmpty ? filteredNames : Array(filteredCounts.keys.sorted()),
                    counts: filteredCounts
                ),
                keyPaths: toolSummary.keyPaths,
                containsRunningWork: toolSummary.containsRunningWork,
                containsFailure: toolSummary.containsFailure,
                containsWarning: toolSummary.containsWarning,
                shortNarration: toolSummary.shortNarration
            )
            : nil
        let hiddenToolCardCount = max(0, summary.hiddenToolCardCount - max(placeholderCount, placeholderNames.count))
        let sanitized = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: hiddenToolCardCount,
            hiddenAssistantCount: summary.hiddenAssistantCount,
            hiddenProgressCount: summary.hiddenProgressCount,
            hiddenNoteCount: summary.hiddenNoteCount,
            toolSummary: filteredToolSummary
        )
        return AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: sanitized.hiddenToolCardCount,
            hiddenAssistantCount: sanitized.hiddenAssistantCount,
            hiddenProgressCount: sanitized.hiddenProgressCount,
            hiddenNoteCount: sanitized.hiddenNoteCount,
            toolSummary: sanitized.toolSummary,
            collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(summary: sanitized)
        )
    }

    static func retaxedAgentControlGroupedHistorySummaryForPresentation(
        _ summary: AgentTranscriptGroupedHistorySummary
    ) -> AgentTranscriptGroupedHistorySummary {
        guard let toolSummary = summary.toolSummary else { return summary }
        let sourceNames = toolSummary.toolNames + Array(toolSummary.toolNameCounts.keys)
        guard sourceNames.contains(where: {
            ClusterToolCategory.classification(forNormalizedToolName: $0).family == .agentControl
        }) else {
            return summary
        }

        let groupSourceNames = toolSummary.toolNameCounts.isEmpty
            ? toolSummary.toolNames
            : Array(toolSummary.toolNameCounts.keys.sorted())
        let retaxedToolGroups = ClusterToolCategory.buildGroups(
            toolNames: groupSourceNames,
            counts: toolSummary.toolNameCounts
        )
        let retaxedToolSummaryBase = AgentTranscriptClusterSummary(
            toolCount: toolSummary.toolCount,
            toolNames: toolSummary.toolNames,
            toolNameCounts: toolSummary.toolNameCounts,
            toolGroups: retaxedToolGroups,
            keyPaths: toolSummary.keyPaths,
            containsRunningWork: toolSummary.containsRunningWork,
            containsFailure: toolSummary.containsFailure,
            containsWarning: toolSummary.containsWarning,
            shortNarration: toolSummary.shortNarration
        )
        let retaxedToolSummary = AgentTranscriptClusterSummary(
            toolCount: retaxedToolSummaryBase.toolCount,
            toolNames: retaxedToolSummaryBase.toolNames,
            toolNameCounts: retaxedToolSummaryBase.toolNameCounts,
            toolGroups: retaxedToolSummaryBase.toolGroups,
            keyPaths: retaxedToolSummaryBase.keyPaths,
            containsRunningWork: retaxedToolSummaryBase.containsRunningWork,
            containsFailure: retaxedToolSummaryBase.containsFailure,
            containsWarning: retaxedToolSummaryBase.containsWarning,
            shortNarration: retaxedToolSummaryBase.shortNarration,
            collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(
                for: retaxedToolSummaryBase,
                fallbackCount: retaxedToolSummaryBase.toolCount
            )
        )
        let retaxedSummary = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: summary.hiddenToolCardCount,
            hiddenAssistantCount: summary.hiddenAssistantCount,
            hiddenProgressCount: summary.hiddenProgressCount,
            hiddenNoteCount: summary.hiddenNoteCount,
            toolSummary: retaxedToolSummary
        )
        return AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: retaxedSummary.hiddenToolCardCount,
            hiddenAssistantCount: retaxedSummary.hiddenAssistantCount,
            hiddenProgressCount: retaxedSummary.hiddenProgressCount,
            hiddenNoteCount: retaxedSummary.hiddenNoteCount,
            toolSummary: retaxedSummary.toolSummary,
            collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(summary: retaxedSummary)
        )
    }

    static func groupedHistorySummary(
        for childBlocks: [AgentTranscriptRenderBlock],
        summarySourceBlocks: [AgentTranscriptRenderBlock]? = nil,
        context: AgentTranscriptProjectionBuildContext
    ) -> AgentTranscriptGroupedHistorySummary {
        var hiddenAssistantCount = 0, hiddenProgressCount = 0, hiddenNoteCount = 0, hiddenToolCardCount = 0
        for block in childBlocks {
            if block.kind == .standaloneTool || block.kind == .activityCluster { hiddenToolCardCount += 1 }
            for row in block.rows {
                if row.hasDisplayableAssistantBody { hiddenAssistantCount += 1 }
                if row.kind == .thinking { hiddenProgressCount += 1 }
                if row.kind == .system || row.kind == .error { hiddenNoteCount += 1 }
            }
        }
        let summaryRows = (summarySourceBlocks ?? childBlocks).flatMap(\.rows)
        let summary = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: hiddenToolCardCount,
            hiddenAssistantCount: hiddenAssistantCount,
            hiddenProgressCount: hiddenProgressCount,
            hiddenNoteCount: hiddenNoteCount,
            toolSummary: clusterSummary(for: summaryRows, context: context)
        )
        return AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: summary.hiddenToolCardCount,
            hiddenAssistantCount: summary.hiddenAssistantCount,
            hiddenProgressCount: summary.hiddenProgressCount,
            hiddenNoteCount: summary.hiddenNoteCount,
            toolSummary: summary.toolSummary,
            collapsedDisplay: AgentTranscriptSummaryTextFormatter.collapsedDisplay(summary: summary)
        )
    }

    static func groupedHistorySections(
        for childBlocks: [AgentTranscriptRenderBlock],
        spanID: UUID,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptGroupedSection] {
        guard !childBlocks.isEmpty else { return [] }
        var sections: [AgentTranscriptGroupedSection] = []
        var currentBlocks: [AgentTranscriptRenderBlock] = []

        func flushSection() {
            guard !currentBlocks.isEmpty else { return }
            let kind = groupedSectionKind(for: currentBlocks)
            let firstChildID = currentBlocks.first?.id ?? UUID().uuidString.lowercased()
            let summary = currentBlocks.contains(where: { $0.kind == .standaloneTool })
                ? clusterSummary(for: currentBlocks.flatMap(\.rows), context: context)
                : nil
            let titleAndIcon = groupedSectionTitleAndIcon(kind: kind, sectionSummary: summary)
            sections.append(.init(
                id: "grouped-section:\(spanID.uuidString.lowercased()):\(firstChildID)",
                kind: kind,
                title: titleAndIcon.title,
                icon: titleAndIcon.icon,
                childBlocks: currentBlocks,
                clusterSummary: summary
            ))
            currentBlocks.removeAll(keepingCapacity: true)
        }

        for block in childBlocks {
            if shouldStartNewGroupedSection(currentBlocks: currentBlocks, nextBlock: block) {
                flushSection()
            }
            currentBlocks.append(block)
        }
        flushSection()
        return sections
    }

    static func shouldStartNewGroupedSection(
        currentBlocks: [AgentTranscriptRenderBlock],
        nextBlock: AgentTranscriptRenderBlock
    ) -> Bool {
        guard let currentBlock = currentBlocks.last else { return false }
        return groupedSectionAffinity(for: currentBlock) != groupedSectionAffinity(for: nextBlock)
    }

    static func groupedSectionAffinity(for block: AgentTranscriptRenderBlock) -> GroupedSectionAffinity {
        switch block.kind {
        case .standaloneTool, .standaloneAssistant:
            .activity
        case .standaloneNote:
            block.rows.contains(where: { $0.kind == .thinking }) ? .activity : .notes
        case .request, .activityCluster, .groupedHistory, .collapsedHistoryRange, .middleSummary, .conclusion:
            .mixed
        }
    }

    static func groupedSectionKind(for childBlocks: [AgentTranscriptRenderBlock]) -> AgentTranscriptGroupedSectionKind {
        var containsTools = false
        var containsAssistant = false
        var containsProgress = false
        var containsNotes = false
        var containsMixed = false

        for block in childBlocks {
            switch block.kind {
            case .standaloneTool:
                containsTools = true
            case .standaloneAssistant:
                containsAssistant = true
            case .standaloneNote:
                if block.rows.contains(where: { $0.kind == .thinking }) {
                    containsProgress = true
                } else {
                    containsNotes = true
                }
            case .request, .activityCluster, .groupedHistory, .collapsedHistoryRange, .middleSummary, .conclusion:
                containsMixed = true
            }
        }

        if containsMixed || containsNotes {
            if containsNotes, !containsMixed, !containsTools, !containsAssistant, !containsProgress {
                return .notes
            }
            return .mixed
        }
        if containsTools {
            return .tools
        }
        if containsAssistant, containsProgress {
            return .mixed
        }
        if containsAssistant {
            return .assistant
        }
        if containsProgress {
            return .progress
        }
        return .mixed
    }

    enum GroupedSectionAffinity {
        case activity
        case notes
        case mixed
    }

    static func groupedSectionTitleAndIcon(
        kind: AgentTranscriptGroupedSectionKind,
        sectionSummary: AgentTranscriptClusterSummary?
    ) -> (title: String?, icon: String?) {
        switch kind {
        case .assistant:
            return ("Assistant updates", "text.bubble")
        case .tools:
            let title = AgentTranscriptSummaryTextFormatter.summaryTitle(for: sectionSummary, fallbackCount: 0, fallbackTitle: "Earlier activity")
            return (title, "folder")
        case .progress:
            return ("Progress", "clock.arrow.trianglehead.counterclockwise.rotate.90")
        case .notes:
            return ("Notes", "info.circle")
        case .mixed:
            return ("Earlier activity", "square.stack.3d.down.right")
        }
    }

    static func clusterSummary(
        for rows: [AgentChatItem],
        context: AgentTranscriptProjectionBuildContext,
        isComputerUseCompanionRun: Bool = false,
        logicalRowGroups: [[AgentChatItem]]? = nil
    ) -> AgentTranscriptClusterSummary? {
        guard !rows.isEmpty else { return nil }
        let shortNarration = latestNarrationText(from: rows).flatMap(AgentTranscriptSummaryTextFormatter.displayNarration)
        // Group summaries can include a buffered assistant omitted from their sections.
        // Only tool rows and displayed narration affect this aggregate, so share it
        // across those views instead of normalizing/grouping the same tools twice.
        let cacheKey = ClusterSummaryCacheKey(
            rowIDs: rows.indices.compactMap { index in
                let kind = rows[index].kind
                return kind == .toolCall || kind == .toolResult ? rows[index].id : nil
            },
            isComputerUseCompanionRun: isComputerUseCompanionRun,
            narrationUTF8: shortNarration.map { Array($0.utf8) }
        )
        if let cached = context.clusterSummaryByRowIDs[cacheKey] {
            return cached
        }
        // Companion clusters preserve the merger's logical grouping: one leaf is one
        // execution even when rows re-derive distinct IDs (e.g. nil invocationID).
        // Every other caller groups rows by the derived stable execution ID.
        // Sort integer indices, never tuples containing a full AgentChatItem. In
        // unoptimized builds a comparator's .last/subscript copies and retains all
        // of that row's payload and attribution fields on every comparison.
        var rowOrders: [(sequenceIndex: Int, timestamp: Date, id: UUID)] = []
        var executions: [AgentTranscriptToolExecution] = []
        func appendExecution(for row: borrowing AgentChatItem) -> Int? {
            guard let execution = AgentTranscriptToolNormalizer.toolExecution(
                for: row, context: context.processingContext
            ) else { return nil }
            let index = executions.count
            rowOrders.append((row.sequenceIndex, row.timestamp, row.id))
            executions.append(execution)
            return index
        }
        var groups: [[Int]]
        if let logicalRowGroups {
            groups = logicalRowGroups.map { rows in rows.indices.compactMap { appendExecution(for: rows[$0]) } }
        } else {
            var byExecutionID: [String: [Int]] = [:]
            for rowIndex in rows.indices {
                guard let index = appendExecution(for: rows[rowIndex]) else { continue }
                byExecutionID[executions[index].stableExecutionID, default: []].append(index)
            }
            groups = Array(byExecutionID.values)
        }
        groups = groups.map { indices in
            indices.sorted { lhs, rhs in
                let left = rowOrders[lhs], right = rowOrders[rhs]
                if left.sequenceIndex == right.sequenceIndex {
                    return left.timestamp < right.timestamp
                }
                return left.sequenceIndex < right.sequenceIndex
            }
        }
        if logicalRowGroups == nil {
            groups.sort { lhs, rhs in
                guard let leftIndex = lhs.last else { return false }
                guard let rightIndex = rhs.last else { return true }
                let left = rowOrders[leftIndex], right = rowOrders[rightIndex]
                if left.sequenceIndex == right.sequenceIndex {
                    if left.timestamp == right.timestamp {
                        return left.id.uuidString < right.id.uuidString
                    }
                    return left.timestamp < right.timestamp
                }
                return left.sequenceIndex < right.sequenceIndex
            }
        }
        let toolExecutions = groups.compactMap { indices -> AgentTranscriptToolExecution? in
            guard let last = indices.last else { return nil }
            return indices.dropLast().reduce(executions[last]) { partial, index in
                mergedToolExecutionMetadata(partial, with: executions[index])
            }
        }
        let renderedSummary = AgentTranscriptSummaryTextFormatter.clusterSummary(
            executions: toolExecutions,
            shortNarration: shortNarration,
            semanticOverride: isComputerUseCompanionRun ? .computerUse : nil,
            processingContext: context.processingContext
        )
        context.clusterSummaryByRowIDs[cacheKey] = renderedSummary
        return renderedSummary
    }

    static func ownedDisplayNarration(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = String(trimmed.prefix(122))
        // The sanitizer only removes NUL Characters. Once the sanitized prefix has more than
        // 120 graphemes, its first 120 boundaries are closed regardless of later input. Otherwise
        // NUL removal may join graphemes or leave too few, so preserve the full-input formatter.
        let input = prefix.sanitizedForDisplay.count > 120 ? prefix : trimmed
        guard let narration = AgentTranscriptSummaryTextFormatter.displayNarration(input) else { return nil }
        // A new bounded UTF-8 buffer, never a Substring/full-body storage reference. Character
        // truncation is the existing policy; UTF-8 byte size is measured, not assumed to be 120.
        return String(decoding: Array(narration.utf8), as: UTF8.self)
    }

    static func latestNarrationText(from rows: [AgentChatItem]) -> String? {
        let latestAssistantText = rows.reversed().first(where: {
            $0.hasDisplayableAssistantBody
        })?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let latestAssistantText {
            return latestAssistantText
        }

        let latestThinkingText = rows.reversed().first(where: {
            $0.kind == .thinking
        })?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let latestThinkingText, !latestThinkingText.isEmpty {
            return latestThinkingText
        }
        return nil
    }

    static func middleSummaryRow(for turn: AgentTranscriptTurn, excludingQuiet: Bool = false) -> AgentChatItem? {
        guard let summary = turn.summary,
              let text = summary.middleSummaryText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
            return nil
        }
        let requestSequence: Int
        let conclusionSequence: Int
        if excludingQuiet, turn.quietLocal != nil {
            // Local summary ordering uses the same retained ordinary source coordinates as
            // exact member removal. The conclusion row itself may still synthesize its
            // documented canonical-tail identity. Fold stamp checks into this existing
            // coordinate-selection pass, without flattened source copies or sizing changes.
            var firstSequence: Int?
            var lastSequence: Int?
            var retainedConclusionSequence: Int?
            for span in turn.responseSpans {
                for activity in span.activities where activity.quietCheckInWakeID == nil {
                    if firstSequence == nil {
                        firstSequence = activity.sequenceIndex
                    }
                    lastSequence = activity.sequenceIndex
                    if activity.id == turn.conclusionActivityID {
                        retainedConclusionSequence = activity.sequenceIndex
                    }
                }
            }
            requestSequence = turn.request?.sequenceIndex ?? firstSequence ?? 0
            conclusionSequence = retainedConclusionSequence ?? max(turn.request?.sequenceIndex ?? 0, (lastSequence ?? 0) + 1)
        } else {
            requestSequence = turn.request?.sequenceIndex ?? (turn.allActivities.first?.sequenceIndex ?? 0)
            conclusionSequence = conclusionRow(for: turn)?.sequenceIndex ?? (turn.allActivities.last?.sequenceIndex ?? requestSequence + 1)
        }
        let sequenceIndex = min(conclusionSequence - 1, requestSequence + 1)
        return AgentChatItem(
            id: summary.middleSummaryItemID,
            timestamp: turn.completedAt ?? turn.lastActivityAt ?? turn.startedAt,
            kind: .system,
            text: text,
            sequenceIndex: max(sequenceIndex, requestSequence),
            isStreaming: false
        )
    }

    static func conclusionRow(for turn: AgentTranscriptTurn, preserveFullCondensedText: Bool = false) -> AgentChatItem? {
        if let conclusionActivityID = turn.conclusionActivityID,
           let activity = turn.allActivities.first(where: { $0.id == conclusionActivityID })
        {
            let text: String? = switch turn.retentionTier {
            case .full, .condensed:
                displayableAssistantText(activity.text)
            case .summary, .archived:
                displayableAssistantText(turn.summary?.compactConclusionText)
                    ?? displayableAssistantText(turn.summary?.conclusionText)
                    ?? displayableAssistantText(activity.text)
            }
            if let text {
                return activity.toItem(text: text, isStreaming: false)
            }
        }
        guard let summary = turn.summary,
              let text = (
                  turn.retentionTier == .condensed && preserveFullCondensedText
                      ? displayableAssistantText(summary.conclusionText) ?? displayableAssistantText(summary.compactConclusionText)
                      : displayableAssistantText(summary.compactConclusionText) ?? displayableAssistantText(summary.conclusionText)
              )
        else {
            return nil
        }
        let sequenceIndex = max(turn.request?.sequenceIndex ?? 0, (turn.allActivities.last?.sequenceIndex ?? 0) + 1)
        return AgentChatItem(
            id: AgentTranscriptIO.deterministicConclusionItemID(for: turn.id),
            timestamp: turn.completedAt ?? turn.lastActivityAt ?? turn.startedAt,
            kind: .assistant,
            text: text,
            sequenceIndex: sequenceIndex,
            isStreaming: false
        )
    }

    static func displayableAssistantText(_ text: String?) -> String? {
        guard let text,
              AgentDisplayableText.hasDisplayableBody(text)
        else {
            return nil
        }
        return text
    }

    static func registerAnchors(
        for turn: AgentTranscriptTurn,
        blocks: [AgentTranscriptRenderBlock],
        into index: inout [UUID: AgentTranscriptAnchor]
    ) {
        if let request = turn.request {
            index[request.id] = .request(turnID: turn.id)
        }
        for span in turn.responseSpans {
            for activity in span.activities {
                guard !isSuppressedActivity(activity) else { continue }
                if activity.id == turn.conclusionActivityID {
                    index[activity.id] = .conclusion(turnID: turn.id, activityID: activity.id)
                } else {
                    index[activity.id] = .activity(turnID: turn.id, spanID: span.id, activityID: activity.id)
                }
            }
        }
        // A compacted conclusion can be a synthetic row with the original source anchor even
        // after its activity leaves the canonical suffix. Retention/reload proof uses this same
        // existing index; neither the synthetic row nor its represented source is a pending wake.
        for block in blocks where block.kind == .conclusion {
            guard let anchor = block.primaryAnchor, case let .conclusion(_, sourceID) = anchor else { continue }
            index[sourceID] = anchor
            for row in block.rows {
                index[row.id] = anchor
            }
        }
        if let summary = turn.summary,
           blocks.contains(where: { $0.rows.contains(where: { $0.id == summary.middleSummaryItemID }) })
        {
            index[summary.middleSummaryItemID] = .summary(turnID: turn.id)
        }
    }

    static func registerBlockAnchors(
        for turn: AgentTranscriptTurn,
        blocks: [AgentTranscriptRenderBlock],
        replyPresentation: Bool,
        into index: inout [AgentTranscriptAnchor: String]
    ) {
        for block in blocks {
            if let primaryAnchor = block.primaryAnchor {
                index[primaryAnchor] = block.id
            }
            guard let spanID = block.spanID else { continue }
            if block.kind == .groupedHistory {
                let anchor = groupedHistoryAnchor(for: turn.id, spanID: spanID)
                if index[anchor] == nil {
                    index[anchor] = block.id
                }
            }
            for activityID in block.activityIDs {
                index[semanticAnchor(for: activityID, in: turn, spanID: spanID)] = block.id
            }
        }

        switch turn.retentionTier {
        case .full:
            return
        case .condensed, .summary:
            let groupedHistoryBlockIDBySpan: [UUID: String] = Dictionary(
                blocks.compactMap { block -> (UUID, String)? in
                    guard block.kind == .groupedHistory, let spanID = block.spanID else { return nil }
                    return (spanID, block.id)
                }, uniquingKeysWith: { first, _ in first }
            )
            let firstGroupedHistoryBlockID = blocks.first(where: { $0.kind == .groupedHistory })?.id
            let conclusionBlockID = blocks.first(where: { $0.kind == .conclusion })?.id
            let requestBlockID = blocks.first(where: { $0.kind == .request })?.id
            let fallbackBlockID = firstGroupedHistoryBlockID ?? conclusionBlockID ?? requestBlockID
            guard let fallbackBlockID else { return }

            if let firstGroupedHistoryBlockID {
                index[summaryAnchor(for: turn.id)] = firstGroupedHistoryBlockID
            }

            for span in turn.responseSpans {
                let spanBlockID = groupedHistoryBlockIDBySpan[span.id] ?? fallbackBlockID
                index[groupedHistoryAnchor(for: turn.id, spanID: span.id)] = spanBlockID
                for activity in span.activities {
                    guard !isSuppressedActivity(activity) else { continue }
                    if activity.id == turn.conclusionActivityID {
                        index[conclusionAnchor(for: activity.id, turnID: turn.id)] = conclusionBlockID ?? spanBlockID
                    } else {
                        let anchor = semanticAnchor(for: activity.id, in: turn, spanID: span.id)
                        if !replyPresentation || index[anchor] == nil { index[anchor] = spanBlockID }
                    }
                }
            }
        case .archived:
            let summaryBlockID = blocks.first(where: { $0.kind == .middleSummary })?.id
            let conclusionBlockID = blocks.first(where: { $0.kind == .conclusion })?.id
            let requestBlockID = blocks.first(where: { $0.kind == .request })?.id
            let fallbackBlockID = summaryBlockID ?? conclusionBlockID ?? requestBlockID
            guard let fallbackBlockID else { return }

            for span in turn.responseSpans {
                for activity in span.activities {
                    guard !isSuppressedActivity(activity) else { continue }
                    if activity.id == turn.conclusionActivityID {
                        index[conclusionAnchor(for: activity.id, turnID: turn.id)] = conclusionBlockID ?? fallbackBlockID
                    } else {
                        let anchor = semanticAnchor(for: activity.id, in: turn, spanID: span.id)
                        if !replyPresentation || index[anchor] == nil { index[anchor] = summaryBlockID ?? fallbackBlockID }
                    }
                }
            }
        }
    }
}

package enum AgentTranscriptAnalyticsBuilder {
    private struct ReadFileDisplayPathReply: Decodable {
        let displayPath: String?

        private enum CodingKeys: String, CodingKey {
            case content
            case totalLines = "total_lines"
            case firstLine = "first_line"
            case lastLine = "last_line"
            case displayPath = "display_path"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // Validate the required read-file fields so an unrelated nested object cannot mask a valid outer reply.
            _ = try container.decode(String.self, forKey: .content)
            _ = try container.decode(Int.self, forKey: .totalLines)
            _ = try container.decode(Int.self, forKey: .firstLine)
            _ = try container.decode(Int.self, forKey: .lastLine)
            displayPath = try container.decodeIfPresent(String.self, forKey: .displayPath)
        }
    }

    private static func turnCharacterCount(_ turn: AgentTranscriptTurn) -> Int {
        var count = turn.request?.text.count ?? 0
        for span in turn.responseSpans {
            for activity in span.activities {
                count += activity.text.count
            }
        }
        return count
    }

    private static func hasToolActivity(_ turn: AgentTranscriptTurn) -> Bool {
        for span in turn.responseSpans {
            for activity in span.activities where activity.itemKind == .toolCall || activity.itemKind == .toolResult {
                return true
            }
        }
        return false
    }

    private static func latestToolResult(_ previous: AgentChatItem?, _ candidate: AgentChatItem) -> AgentChatItem {
        guard let previous else { return candidate }
        if candidate.sequenceIndex != previous.sequenceIndex {
            return candidate.sequenceIndex > previous.sequenceIndex ? candidate : previous
        }
        // Stable transcript ordering keeps the last stored activity when both keys tie.
        return candidate.timestamp >= previous.timestamp ? candidate : previous
    }

    private static func streamingAppendCharacterDelta(
        from previousFinal: AgentTranscriptTurn,
        to currentFinal: AgentTranscriptTurn
    ) -> Int? {
        guard previousFinal.request?.id == currentFinal.request?.id,
              previousFinal.request?.text.utf8.count == currentFinal.request?.text.utf8.count,
              previousFinal.responseSpans.count == currentFinal.responseSpans.count,
              !currentFinal.responseSpans.isEmpty
        else {
            return nil
        }
        let lastSpanIdx = currentFinal.responseSpans.count - 1
        for idx in 0 ..< lastSpanIdx {
            let prevSpan = previousFinal.responseSpans[idx]
            let currSpan = currentFinal.responseSpans[idx]
            guard prevSpan.id == currSpan.id, prevSpan.activities.count == currSpan.activities.count else {
                return nil
            }
            for actIdx in 0 ..< currSpan.activities.count {
                guard prevSpan.activities[actIdx].id == currSpan.activities[actIdx].id,
                      prevSpan.activities[actIdx].text.utf8.count == currSpan.activities[actIdx].text.utf8.count
                else {
                    return nil
                }
            }
        }
        let prevActs = previousFinal.responseSpans[lastSpanIdx].activities
        let currActs = currentFinal.responseSpans[lastSpanIdx].activities
        guard prevActs.count == currActs.count, !currActs.isEmpty else { return nil }
        let lastActIdx = currActs.count - 1
        for actIdx in 0 ..< lastActIdx {
            guard prevActs[actIdx].id == currActs[actIdx].id,
                  prevActs[actIdx].text.utf8.count == currActs[actIdx].text.utf8.count
            else {
                return nil
            }
        }
        let prevLast = prevActs[lastActIdx]
        let currLast = currActs[lastActIdx]
        guard prevLast.id == currLast.id else { return nil }
        let prevUTF8 = prevLast.text.utf8
        let currUTF8 = currLast.text.utf8
        let prevCount = prevUTF8.count
        let currCount = currUTF8.count
        guard currCount >= prevCount else { return nil }
        if currCount == prevCount {
            return prevUTF8.suffix(32).elementsEqual(currUTF8.suffix(32)) ? 0 : nil
        }
        guard prevCount > 0 else {
            return currLast.text.count
        }
        // O(1) prefix + boundary verification: ensure no combining-mark cluster crosses the split.
        let headCheck = min(32, prevCount)
        guard prevUTF8.prefix(headCheck).elementsEqual(currUTF8.prefix(headCheck)) else { return nil }
        let tailCheck = min(32, prevCount)
        let prevTailStart = prevUTF8.index(prevUTF8.startIndex, offsetBy: prevCount - tailCheck)
        let currSplitIndex = currUTF8.index(currUTF8.startIndex, offsetBy: prevCount)
        let currTailStart = currUTF8.index(currUTF8.startIndex, offsetBy: prevCount - tailCheck)
        guard prevUTF8[prevTailStart ..< prevUTF8.endIndex].elementsEqual(currUTF8[currTailStart ..< currSplitIndex]) else {
            return nil
        }
        let byteBefore = prevUTF8[prevUTF8.index(before: prevUTF8.endIndex)]
        let byteAfter = currUTF8[currSplitIndex]
        guard byteBefore < 0x80, byteAfter < 0x80 else {
            return nil
        }
        return currLast.text[currSplitIndex...].count
    }

    package static func buildUpdatingFinalTurn(
        from transcript: AgentTranscript,
        previousTranscript: AgentTranscript,
        previousSnapshot: AgentTranscriptAnalyticsSnapshot,
        selectedAgent: AgentProviderKind?
    ) -> AgentTranscriptAnalyticsSnapshot? {
        guard previousSnapshot.selectedAgent == selectedAgent,
              let previousTranscriptCharacterCount = previousSnapshot.transcriptCharacterCount,
              transcript.turns.count == previousTranscript.turns.count,
              let previousFinal = previousTranscript.turns.last,
              let currentFinal = transcript.turns.last,
              previousFinal.id == currentFinal.id,
              !hasToolActivity(previousFinal),
              !hasToolActivity(currentFinal)
        else {
            return nil
        }
        let nextCharacterCount: Int
        if let delta = streamingAppendCharacterDelta(from: previousFinal, to: currentFinal) {
            nextCharacterCount = previousTranscriptCharacterCount + delta
        } else {
            let unchangedPrefixCharacterCount = previousTranscriptCharacterCount - turnCharacterCount(previousFinal)
            guard unchangedPrefixCharacterCount >= 0 else { return nil }
            nextCharacterCount = unchangedPrefixCharacterCount + turnCharacterCount(currentFinal)
        }
        return AgentTranscriptAnalyticsSnapshot(
            observedReadFiles: previousSnapshot.observedReadFiles,
            latestWorkspaceContextItem: previousSnapshot.latestWorkspaceContextItem,
            latestManageSelectionItem: previousSnapshot.latestManageSelectionItem,
            latestContextBuilderItem: previousSnapshot.latestContextBuilderItem,
            selectedAgent: selectedAgent,
            transcriptCharacterCount: nextCharacterCount
        )
    }

    package static func build(from transcript: AgentTranscript, selectedAgent: AgentProviderKind?, visitRequest: ((AgentTranscriptRequestAnchor) -> Void)? = nil) -> AgentTranscriptAnalyticsSnapshot {
        var observedReadFiles = Set<String>()
        var latestWorkspaceContextItem: AgentChatItem?
        var latestManageSelectionItem: AgentChatItem?
        var latestContextBuilderItem: AgentChatItem?
        var transcriptCharacterCount = 0

        for turn in transcript.turns {
            transcriptCharacterCount += turn.request?.text.count ?? 0
            if let request = turn.request {
                visitRequest?(request)
            }
            for span in turn.responseSpans {
                for activity in span.activities {
                    transcriptCharacterCount += activity.text.count
                    guard activity.itemKind == .toolCall || activity.itemKind == .toolResult,
                          !AgentTranscriptToolVisibilityPolicy.shouldSuppressActivity(activity)
                    else {
                        continue
                    }
                    let row = activity.toItem()
                    guard let normalizedToolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(row.toolName)?.lowercased() else {
                        continue
                    }
                    if row.kind == .toolCall, normalizedToolName == "read_file",
                       let args = ToolJSON.decodeArgs(ToolArgsDTOs.ReadFileArgs.self, from: row.toolArgsJSON),
                       let path = args.path?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !path.isEmpty
                    {
                        observedReadFiles.insert(path)
                    }
                    guard row.kind == .toolResult else { continue }
                    switch normalizedToolName {
                    case "workspace_context":
                        latestWorkspaceContextItem = latestToolResult(latestWorkspaceContextItem, row)
                    case "manage_selection":
                        latestManageSelectionItem = latestToolResult(latestManageSelectionItem, row)
                    case "context_builder":
                        latestContextBuilderItem = latestToolResult(latestContextBuilderItem, row)
                    case "read_file":
                        if let dto = ToolJSON.decodeResult(ReadFileDisplayPathReply.self, from: row.toolResultJSON),
                           let path = dto.displayPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !path.isEmpty
                        {
                            observedReadFiles.insert(path)
                        }
                    default:
                        break
                    }
                }
            }
        }

        return AgentTranscriptAnalyticsSnapshot(
            observedReadFiles: observedReadFiles,
            latestWorkspaceContextItem: latestWorkspaceContextItem,
            latestManageSelectionItem: latestManageSelectionItem,
            latestContextBuilderItem: latestContextBuilderItem,
            selectedAgent: selectedAgent,
            transcriptCharacterCount: transcriptCharacterCount
        )
    }
}
