import Foundation
import RepoPromptDesignSystem

/// The scroll container receives individually realizable leaves, never a history-sized child view.
struct AgentTranscriptRenderEntries {
    struct AssistantChunk: Equatable {
        let slice: MarkdownChunkSlice
        let isFirstChunk: Bool
        let isLastChunk: Bool
    }

    struct Entry: Identifiable {
        enum ID: Hashable {
            case block(String)
            case row(block: String, item: UUID)
            case assistantChunk(block: String, item: UUID, startUTF8: Int)
        }

        let id: ID
        let block: AgentTranscriptRenderBlock
        let item: AgentChatItem?
        let assistantChunk: AssistantChunk?
        let isFirstInBlock: Bool
        let groupedChildren: [GroupEntry]
        let groupedRowCount: Int
    }

    struct GroupEntry: Identifiable {
        enum ID: Hashable {
            case header(String)
            case row(section: String, block: String, item: UUID)
        }

        enum Content {
            case header(AgentTranscriptGroupedSection)
            case row(AgentTranscriptRenderBlock, AgentChatItem)
        }

        let id: ID
        let content: Content
        let spacingBefore: CGFloat
    }

    struct DefaultRenderMetadata: Equatable {
        let activeContextBuilderCallItemID: UUID?
        let activeContextBuilderResultItemID: UUID?
        let mostRecentEditItemID: UUID?
    }

    /// Build once with the projection. Scroll geometry updates only read these values.
    struct Navigation {
        var responseIDs: [String] = []
        var indexByResponseID: [String: Int] = [:]
        var hasExpandableTools = false
        var hasCollapsedRange = false

        mutating func append(_ block: AgentTranscriptRenderBlock) {
            switch block.kind {
            case .conclusion, .standaloneAssistant, .groupedHistory:
                if !block.rows.isEmpty {
                    indexByResponseID[block.id] = responseIDs.count
                    responseIDs.append(block.id)
                }
            case .collapsedHistoryRange:
                hasCollapsedRange = true
            default:
                break
            }
            if !hasExpandableTools {
                hasExpandableTools = block.supportsActivityExpansion
                    || block.rows.contains { $0.kind == .toolCall || $0.kind == .toolResult }
            }
        }
    }

    let navigation: Navigation
    let entries: [Entry]
    let defaultRenderMetadata: DefaultRenderMetadata
    private let sourceBlocks: [AgentTranscriptRenderBlock]
    private let sourceRecentAssistantItemIDs: Set<UUID>
    private let lastBlockEntryStartIndex: Int
    private let lastBlockHasToolRows: Bool

    @MainActor
    init(
        blocks: [AgentTranscriptRenderBlock],
        recentAssistantItemIDs: Set<UUID> = [],
        reusing previous: AgentTranscriptRenderEntries? = nil
    ) {
        // A footer or status publication can reuse the exact immutable block buffer.
        // A changed suffix or a change to chunk eligibility still needs fresh entries.
        if let previous,
           Self.sameArrayStorage(blocks, previous.sourceBlocks),
           recentAssistantItemIDs == previous.sourceRecentAssistantItemIDs
        {
            self = previous
            return
        }
        if let previous,
           blocks.count == previous.sourceBlocks.count,
           blocks.count >= 1,
           recentAssistantItemIDs == previous.sourceRecentAssistantItemIDs,
           !previous.lastBlockHasToolRows,
           let lastBlock = blocks.last, let priorTail = previous.sourceBlocks.last,
           lastBlock.id == priorTail.id, lastBlock.kind == priorTail.kind,
           lastBlock.rows.isEmpty == priorTail.rows.isEmpty,
           lastBlock.kind != .activityCluster,
           lastBlock.kind != .groupedHistory,
           lastBlock.kind != .collapsedHistoryRange,
           !lastBlock.rows.contains(where: { $0.kind == .toolCall || $0.kind == .toolResult }),
           Self.prefixMatches(blocks: blocks, previous: previous)
        {
            var entries = Array(previous.entries.prefix(previous.lastBlockEntryStartIndex))
            Self.appendEntries(for: lastBlock, recentAssistantItemIDs: recentAssistantItemIDs, to: &entries)
            self.entries = entries
            navigation = previous.navigation
            defaultRenderMetadata = previous.defaultRenderMetadata
            sourceBlocks = blocks
            sourceRecentAssistantItemIDs = recentAssistantItemIDs
            lastBlockEntryStartIndex = previous.lastBlockEntryStartIndex
            lastBlockHasToolRows = false
            return
        }

        var entries: [Entry] = []
        var lastStart = 0
        var navigation = Navigation()
        for (blockIndex, block) in blocks.enumerated() {
            navigation.append(block)
            if blockIndex == blocks.count - 1 {
                lastStart = entries.count
            }
            Self.appendEntries(for: block, recentAssistantItemIDs: recentAssistantItemIDs, to: &entries)
        }
        self.entries = entries
        self.navigation = navigation
        defaultRenderMetadata = Self.computeDefaultRenderMetadata(blocks: blocks)
        sourceBlocks = blocks
        sourceRecentAssistantItemIDs = recentAssistantItemIDs
        lastBlockEntryStartIndex = lastStart
        lastBlockHasToolRows = blocks.last.map { block in
            block.kind == .activityCluster || block.kind == .groupedHistory
                || block.rows.contains(where: { $0.kind == .toolCall || $0.kind == .toolResult })
        } ?? false
    }

    func matches(
        blocks: [AgentTranscriptRenderBlock],
        recentAssistantItemIDs: Set<UUID>
    ) -> Bool {
        guard recentAssistantItemIDs == sourceRecentAssistantItemIDs,
              blocks.count == sourceBlocks.count
        else {
            return false
        }
        if Self.sameArrayStorage(blocks, sourceBlocks) {
            return true
        }
        for idx in blocks.indices {
            if !Self.blockSharesUnchangedStorage(blocks[idx], sourceBlocks[idx]) {
                return false
            }
        }
        return true
    }

    private static func sameArrayStorage<T>(_ lhs: [T], _ rhs: [T]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if lhs.isEmpty { return true }
        return lhs.withUnsafeBufferPointer { lb in
            rhs.withUnsafeBufferPointer { rb in
                lb.baseAddress == rb.baseAddress
            }
        }
    }

    private static func blockSharesUnchangedStorage(
        _ lhs: AgentTranscriptRenderBlock,
        _ rhs: AgentTranscriptRenderBlock
    ) -> Bool {
        guard lhs.id == rhs.id,
              lhs.kind == rhs.kind,
              lhs.turnID == rhs.turnID,
              lhs.spanID == rhs.spanID,
              lhs.defaultPresentation == rhs.defaultPresentation,
              lhs.isArchived == rhs.isArchived,
              lhs.retentionTier == rhs.retentionTier,
              lhs.primaryAnchor == rhs.primaryAnchor,
              lhs.anchorActivityID == rhs.anchorActivityID,
              lhs.clusterSummary == rhs.clusterSummary,
              lhs.collapsedHistoryRange == rhs.collapsedHistoryRange,
              sameArrayStorage(lhs.rows, rhs.rows),
              sameArrayStorage(lhs.activityIDs, rhs.activityIDs)
        else {
            return false
        }
        switch (lhs.groupedHistory, rhs.groupedHistory) {
        case (nil, nil):
            break
        case let (l?, r?):
            guard sameArrayStorage(l.sections, r.sections), l.summary == r.summary else {
                return false
            }
        default:
            return false
        }
        return true
    }

    private static func prefixMatches(
        blocks: [AgentTranscriptRenderBlock],
        previous: AgentTranscriptRenderEntries
    ) -> Bool {
        let prefixCount = blocks.count - 1
        guard prefixCount == previous.sourceBlocks.count - 1 else { return false }
        for idx in 0 ..< prefixCount {
            if !blockSharesUnchangedStorage(blocks[idx], previous.sourceBlocks[idx]) {
                return false
            }
        }
        return true
    }

    @MainActor
    private static func appendEntries(
        for block: AgentTranscriptRenderBlock,
        recentAssistantItemIDs: Set<UUID>,
        to entries: inout [Entry]
    ) {
        switch block.kind {
        case .activityCluster, .groupedHistory, .collapsedHistoryRange:
            let (children, rowCount) = Self.groupEntries(for: block)
            entries.append(.init(
                id: .block(block.id),
                block: block,
                item: nil,
                assistantChunk: nil,
                isFirstInBlock: true,
                groupedChildren: children,
                groupedRowCount: rowCount
            ))
        default:
            for (offset, item) in block.rows.enumerated() {
                if shouldEmitAssistantChunks(item: item, recentAssistantItemIDs: recentAssistantItemIDs) {
                    let planned = MarkdownChunkPlanCache.shared.plan(for: item.text)
                    if !planned.frozen.isEmpty {
                        for (chunkIndex, slice) in planned.frozen.enumerated() {
                            entries.append(.init(
                                id: .assistantChunk(block: block.id, item: item.id, startUTF8: slice.startUTF8),
                                block: block,
                                item: item,
                                assistantChunk: .init(
                                    slice: slice,
                                    isFirstChunk: chunkIndex == 0,
                                    isLastChunk: false
                                ),
                                isFirstInBlock: offset == 0 && chunkIndex == 0,
                                groupedChildren: [],
                                groupedRowCount: 0
                            ))
                        }
                        entries.append(.init(
                            id: .assistantChunk(block: block.id, item: item.id, startUTF8: planned.tail.startUTF8),
                            block: block,
                            item: item,
                            assistantChunk: .init(
                                slice: planned.tail,
                                isFirstChunk: false,
                                isLastChunk: true
                            ),
                            isFirstInBlock: false,
                            groupedChildren: [],
                            groupedRowCount: 0
                        ))
                        continue
                    }
                }
                entries.append(.init(
                    id: .row(block: block.id, item: item.id),
                    block: block,
                    item: item,
                    assistantChunk: nil,
                    isFirstInBlock: offset == 0,
                    groupedChildren: [],
                    groupedRowCount: 0
                ))
            }
        }
    }

    private static func computeDefaultRenderMetadata(blocks: [AgentTranscriptRenderBlock]) -> DefaultRenderMetadata {
        var latestContextBuilderCall: AgentChatItem?
        var latestContextBuilderResult: AgentChatItem?
        var mostRecentEditID: UUID?

        func inspect(_ item: AgentChatItem) {
            if mostRecentEditID == nil, isAutoExpandableEditToolResult(item) {
                mostRecentEditID = item.id
            }
            if item.kind == .toolCall, latestContextBuilderCall == nil,
               normalizedToolCardName(item.toolName) == "context_builder"
            {
                latestContextBuilderCall = item
            } else if item.kind == .toolResult, latestContextBuilderResult == nil,
                      normalizedToolCardName(item.toolName) == "context_builder"
            {
                latestContextBuilderResult = item
            }
        }

        func visitBlockReversed(_ block: AgentTranscriptRenderBlock) {
            switch block.kind {
            case .activityCluster:
                guard block.defaultPresentation == .expanded else { return }
                for item in block.rows.reversed() {
                    inspect(item)
                    if mostRecentEditID != nil, latestContextBuilderCall != nil, latestContextBuilderResult != nil {
                        return
                    }
                }
            case .groupedHistory:
                guard block.defaultPresentation == .expanded, let groupedHistory = block.groupedHistory else { return }
                for section in groupedHistory.sections.reversed() {
                    for child in section.childBlocks.reversed() {
                        visitBlockReversed(child)
                        if mostRecentEditID != nil, latestContextBuilderCall != nil, latestContextBuilderResult != nil {
                            return
                        }
                    }
                }
            case .request, .standaloneAssistant, .standaloneTool, .standaloneNote, .middleSummary, .conclusion:
                for item in block.rows.reversed() {
                    inspect(item)
                    if mostRecentEditID != nil, latestContextBuilderCall != nil, latestContextBuilderResult != nil {
                        return
                    }
                }
            case .collapsedHistoryRange:
                return
            }
        }

        for block in blocks.reversed() {
            visitBlockReversed(block)
            if mostRecentEditID != nil, latestContextBuilderCall != nil, latestContextBuilderResult != nil {
                break
            }
        }

        let activeCallID: UUID? = {
            guard let call = latestContextBuilderCall else { return nil }
            if let result = latestContextBuilderResult, result.sequenceIndex > call.sequenceIndex {
                return nil
            }
            return call.id
        }()
        let activeResultID: UUID? = {
            guard let result = latestContextBuilderResult else { return nil }
            if let call = latestContextBuilderCall, call.sequenceIndex > result.sequenceIndex {
                return nil
            }
            return result.id
        }()
        return DefaultRenderMetadata(
            activeContextBuilderCallItemID: activeCallID,
            activeContextBuilderResultItemID: activeResultID,
            mostRecentEditItemID: mostRecentEditID
        )
    }

    private static func shouldEmitAssistantChunks(
        item: AgentChatItem,
        recentAssistantItemIDs: Set<UUID>
    ) -> Bool {
        guard item.kind == .assistant || item.kind == .assistantInline else { return false }
        guard item.isStreaming || recentAssistantItemIDs.contains(item.id) else { return false }
        return MarkdownChunkPlanner.shouldUseChunkedRenderer(
            isMarkdown: true,
            allowsStreamingSegmentation: true,
            text: item.text
        )
    }

    private static func groupEntries(for block: AgentTranscriptRenderBlock) -> ([GroupEntry], Int) {
        var entries: [GroupEntry] = []
        var rowCount = 0
        for section in block.groupedHistory?.sections ?? [] {
            let start = entries.count
            if section.title != nil || section.clusterSummary != nil {
                entries.append(.init(id: .header(section.id), content: .header(section), spacingBefore: start == 0 ? 2 : 12))
            }
            for child in section.childBlocks {
                for (offset, item) in child.rows.enumerated() {
                    let spacing: CGFloat = if entries.count == start {
                        start == 0 ? 2 : 12
                    } else {
                        offset == 0 ? 6 : 4
                    }
                    entries.append(.init(
                        id: .row(section: section.id, block: child.id, item: item.id),
                        content: .row(child, item),
                        spacingBefore: spacing
                    ))
                    rowCount += 1
                }
            }
        }
        return (entries, rowCount)
    }
}
