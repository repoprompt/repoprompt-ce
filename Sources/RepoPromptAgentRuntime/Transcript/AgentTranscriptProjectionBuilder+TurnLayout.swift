import CryptoKit
import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

extension AgentTranscriptProjectionBuilder {
    /// Descriptor-level mirror of `groupedHistoryCollapsePlan`'s nil/non-nil decision so
    /// the probe answers "would collapse" without constructing blocks or cluster
    /// summaries. Per-span leaves share one spanID, so the plan's cross-span walk-back
    /// guard has no descriptor equivalent.
    static func groupedHistoryDescriptorsWouldCollapse(
        _ leafDescriptors: [CollapsibleLeafDescriptor],
        detailedToolTailLimit: Int,
        replyPresentation: Bool = false
    ) -> Bool {
        let contentDescriptors = leafDescriptors.filter { $0.kind != .conclusion }
        let toolIndices = contentDescriptors.indices.filter {
            contentDescriptors[$0].kind == .standaloneTool || contentDescriptors[$0].kind == .activityCluster
        }
        guard !toolIndices.isEmpty else { return false }
        let collapsedPrefix: ArraySlice<CollapsibleLeafDescriptor>
        if detailedToolTailLimit <= 0 {
            collapsedPrefix = contentDescriptors[...]
        } else {
            guard toolIndices.count > detailedToolTailLimit else { return false }
            let firstKeptToolIndex = toolIndices[toolIndices.count - detailedToolTailLimit]
            var detailedStartIndex = firstKeptToolIndex
            while detailedStartIndex > 0 {
                let previousDescriptor = contentDescriptors[detailedStartIndex - 1]
                if previousDescriptor.kind == .standaloneTool || previousDescriptor.kind == .activityCluster {
                    break
                }
                detailedStartIndex -= 1
            }
            collapsedPrefix = contentDescriptors.prefix(detailedStartIndex)
        }
        guard !collapsedPrefix.isEmpty else { return false }
        // Every qualifying prefix contains an omitted tool or cluster, which remains
        // grouped even when replies split that prefix. No reply scan is needed here.
        if replyPresentation { return true }
        // The plan returns nil when the whole prefix buffers into one leading assistant.
        if collapsedPrefix.count == 1,
           shouldBufferLeadingAssistant(in: collapsedPrefix)
        {
            return false
        }
        return true
    }

    static func normalizedFrozenDetailedToolTailLimit(for turn: AgentTranscriptTurn, excludingQuiet: Bool = false) -> Int? {
        guard turn.retentionTier == .full,
              turn.isCompleted,
              let rawFrozen = turn.frozenDetailedToolTailLimit
        else {
            return nil
        }
        let frozen = max(0, rawFrozen)
        guard standaloneToolBlockCount(for: turn, excludingQuiet: excludingQuiet) > frozen else { return nil }
        return groupedHistoryWouldCollapse(in: turn, detailedToolTailLimit: frozen, excludingQuiet: excludingQuiet) ? frozen : nil
    }

    static func detailedToolTailLimits(for transcript: AgentTranscript, excludingQuiet: Bool = false) -> [UUID: Int] {
        var remainingBudget = globalDetailedToolTailLimit
        var limits: [UUID: Int] = [:]

        for canonicalTurn in transcript.turns.reversed() {
            if remainingBudget <= 0 {
                break
            }
            let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(canonicalTurn) : canonicalTurn
            guard turn.retentionTier == .full else {
                continue
            }
            let visibleToolCeiling = normalizedFrozenDetailedToolTailLimit(for: turn, excludingQuiet: excludingQuiet)
                ?? standaloneToolBlockCount(for: turn, excludingQuiet: excludingQuiet)
            let visibleToolCount = min(visibleToolCeiling, remainingBudget)
            if visibleToolCount > 0 {
                limits[turn.id] = visibleToolCount
                remainingBudget -= visibleToolCount
            }
        }

        return limits
    }

    static func effectiveDetailedToolTailLimit(for turn: AgentTranscriptTurn) -> Int {
        guard turn.retentionTier == .full else { return 0 }
        if let frozen = normalizedFrozenDetailedToolTailLimit(for: turn) {
            return frozen
        }
        return min(standaloneToolBlockCount(for: turn), globalDetailedToolTailLimit)
    }

    package static func projectionProtection(
        for transcript: AgentTranscript,
        viewportState: AgentTranscriptViewportState
    ) -> AgentTranscriptProjectionProtection {
        guard viewportState.isDetachedFromLiveBottom,
              let authority = viewportState.effectiveDetachedAuthority
        else {
            return .none
        }
        if let targetTurnID = authority.targetID.flatMap({ turnID(for: $0, in: transcript) }) {
            return .protectedTurn(targetTurnID)
        }
        if let anchorTurnID = authority.anchor.map(turnID(for:)) {
            return .protectedTurn(anchorTurnID)
        }
        if let sequenceIndex = authority.sequenceIndex,
           let sequenceTurnID = turnID(containingSequenceIndex: sequenceIndex, in: transcript)
        {
            return .protectedTurn(sequenceTurnID)
        }
        return .none
    }

    static func turnID(
        for targetID: AgentTranscriptViewportTargetID,
        in transcript: AgentTranscript
    ) -> UUID? {
        switch targetID {
        case let .row(rowID):
            transcript.turns.first { turn in
                turn.request?.id == rowID || turn.allActivities.contains(where: { $0.id == rowID })
            }?.id
        case .block:
            nil
        }
    }

    static func turnID(for anchor: AgentTranscriptAnchor) -> UUID {
        switch anchor {
        case let .request(turnID), let .summary(turnID), let .groupedHistory(turnID, _):
            turnID
        case let .activity(turnID, _, _), let .conclusion(turnID, _):
            turnID
        }
    }

    static func turnID(
        containingSequenceIndex sequenceIndex: Int,
        in transcript: AgentTranscript
    ) -> UUID? {
        transcript.turns.first { turn in
            if turn.request?.sequenceIndex == sequenceIndex {
                return true
            }
            return turn.allActivities.contains(where: { $0.sequenceIndex == sequenceIndex })
        }?.id
    }

    static func preferredDetailedToolTailLimit(for turn: AgentTranscriptTurn) -> Int {
        isEligibleForDetailedTailBoost(in: turn)
            ? boostedDetailedToolActivityThreshold
            : fullTurnDetailedActivityThreshold
    }

    static func isEligibleForDetailedTailBoost(in turn: AgentTranscriptTurn) -> Bool {
        var previousSpanExceededBaseThreshold = false
        for span in turn.responseSpans {
            let orderedActivities = activitiesInRenderOrder(span.activities)
            var seenStandaloneToolBlockCount = 0
            var hasOpenStandaloneToolBlock = false
            var openToolExecutionID: String?
            for activity in orderedActivities {
                guard !isSuppressedActivity(activity) else { continue }
                switch classify(activity: activity, in: turn) {
                case .standaloneTool:
                    let executionID = activity.toolExecution?.stableExecutionID
                    let startsNewBlock = !hasOpenStandaloneToolBlock || openToolExecutionID != executionID
                    guard startsNewBlock else { continue }
                    hasOpenStandaloneToolBlock = true
                    openToolExecutionID = executionID
                    if isDetailedTailBoostTool(activity: activity) {
                        return !previousSpanExceededBaseThreshold
                            && seenStandaloneToolBlockCount <= fullTurnDetailedActivityThreshold
                    }
                    seenStandaloneToolBlockCount += 1
                case .conclusion, .standaloneAssistant, .standaloneNote:
                    hasOpenStandaloneToolBlock = false
                    openToolExecutionID = nil
                }
            }
            if seenStandaloneToolBlockCount > fullTurnDetailedActivityThreshold {
                previousSpanExceededBaseThreshold = true
            }
        }
        return false
    }

    static func isDetailedTailBoostTool(activity: AgentTranscriptActivity) -> Bool {
        guard activity.itemKind == .toolCall || activity.itemKind == .toolResult else { return false }
        let toolName = AgentTranscriptToolNormalizer.normalizedToolName(activity.toolExecution?.toolName) ?? ""
        return detailedToolTailBoostToolNames.contains(toolName)
    }

    static func standaloneToolBlockCount(for turn: AgentTranscriptTurn, excludingQuiet: Bool = false) -> Int {
        var emittedConclusionActivityIDs = Set<UUID>()
        return turn.responseSpans.reduce(into: 0) { partial, span in
            let kinds = fullSpanLeafBlockKinds(
                for: span,
                in: turn,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs, excludingQuiet: excludingQuiet
            )
            // A companion cluster is one visible tool leaf for tail-budget purposes.
            partial += kinds.count(where: { $0 == .standaloneTool || $0 == .activityCluster })
        }
    }

    static func blocksForTurn(
        _ turn: AgentTranscriptTurn,
        archived: Bool,
        detailedToolTailLimit: Int,
        context: AgentTranscriptProjectionBuildContext,
        protectDetachedFocus: Bool
    ) -> [AgentTranscriptRenderBlock] {
        let unsortedBlocks: [AgentTranscriptRenderBlock] = if protectDetachedFocus, turn.retentionTier != .archived {
            fullBlocks(
                for: turn,
                archived: archived,
                detailedToolTailLimit: standaloneToolBlockCount(for: turn),
                context: context
            )
        } else {
            switch turn.retentionTier {
            case .full:
                fullBlocks(
                    for: turn,
                    archived: archived,
                    detailedToolTailLimit: detailedToolTailLimit,
                    context: context
                )
            case .condensed, .summary:
                compactTierBlocks(
                    for: turn,
                    archived: archived,
                    context: context
                )
            case .archived:
                if context.replyPresentation {
                    archivedReplyBlocks(for: turn, archived: archived, context: context)
                } else {
                    compactedBlocks(for: turn, archived: archived, context: context)
                }
            }
        }
        if context.replyPresentation, turn.retentionTier != .full, !protectDetachedFocus { return unsortedBlocks }
        guard unsortedBlocks.count > 1 else { return unsortedBlocks }
        let sequences = unsortedBlocks.map(blockSequenceIndex)
        return unsortedBlocks.indices.sorted { lhs, rhs in
            sequences[lhs] == sequences[rhs] ? lhs < rhs : sequences[lhs] < sequences[rhs]
        }.map { unsortedBlocks[$0] }
    }

    static func blockSequenceIndex(_ block: AgentTranscriptRenderBlock) -> Int {
        // Inline messages are only a subset of a group's children, not its ordering key.
        if block.kind != .groupedHistory, let rowSequence = block.rows.map(\.sequenceIndex).min() {
            return rowSequence
        }
        if let groupedHistory = block.groupedHistory {
            let childSequences = groupedHistory.sections
                .flatMap(\.childBlocks)
                .map(blockSequenceIndex)
            if let childSequence = childSequences.min() {
                return childSequence
            }
        }
        return Int.max
    }

    static func estimatedBlockCount(for turn: AgentTranscriptTurn, detailedToolTailLimit: Int) -> Int {
        switch turn.retentionTier {
        case .full:
            estimatedFullBlockCount(for: turn, detailedToolTailLimit: detailedToolTailLimit)
        case .condensed, .summary:
            compactTierCount(for: turn, countingRows: false)
        case .archived:
            0
        }
    }

    static func compactedVisibleRowCount(for turn: AgentTranscriptTurn) -> Int {
        compactedRows(for: turn).count
    }

    static func compactTierCount(for turn: AgentTranscriptTurn, countingRows: Bool) -> Int {
        var count = turn.request == nil ? 0 : 1
        count += recoveryDiagnosticBlocks(for: turn, archived: false).count
        var emittedConclusionActivityIDs = Set<UUID>()
        for span in turn.responseSpans {
            if span.activities.isEmpty {
                if span.collapsedSummary != nil {
                    count += 1
                }
                continue
            }
            let leafDescriptors = fullSpanLeafDescriptors(
                for: span,
                in: turn,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs
            )
            if leafDescriptors.contains(where: { $0.kind != .conclusion }) {
                count += 1
            }
            count += leafDescriptors
                .filter { $0.kind == .conclusion }
                .reduce(0) { $0 + (countingRows ? $1.rowCount : 1) }
        }
        if emittedConclusionActivityIDs.isEmpty, conclusionRow(for: turn) != nil {
            count += 1
        }
        return count
    }

    static func compactedRows(for turn: AgentTranscriptTurn) -> [AgentChatItem] {
        var rows: [AgentChatItem] = []
        if let request = turn.request?.toItem() {
            rows.append(request)
        }
        // Recovery notices precede the turn's summarized work (the fresh thread starts
        // before any retained activity), so they sit directly after the request — the
        // same fixed position the block builders and history get_session use.
        rows.append(
            contentsOf: turn.summary?.normalizedRecoveryDiagnostics.map(recoveryDiagnosticRow) ?? []
        )
        if let summaryRow = middleSummaryRow(for: turn) {
            rows.append(summaryRow)
        }
        if let conclusionRow = conclusionRow(for: turn) {
            rows.append(conclusionRow)
        }
        return rows
    }

    /// Rebuilds the original system/error notice kind for a summary-carried diagnostic,
    /// reusing the originating activity's identity so anchors and cutoff handling stay
    /// stable and the notice renders exactly once.
    static func recoveryDiagnosticRow(
        _ diagnostic: AgentTranscriptRecoveryDiagnostic
    ) -> AgentChatItem {
        AgentChatItem(
            id: diagnostic.id,
            timestamp: diagnostic.timestamp,
            kind: diagnostic.itemKind,
            text: diagnostic.text,
            sequenceIndex: diagnostic.sequenceIndex,
            isStreaming: false,
            recoveryDiagnostic: diagnostic
        )
    }

    /// Standalone-note blocks for a turn's summary-carried recovery diagnostics. Skips
    /// any diagnostic whose originating row is still among the turn's retained
    /// activities — the live row already renders, so a second block would collide on
    /// `activityBlockID`.
    static func recoveryDiagnosticBlocks(
        for turn: AgentTranscriptTurn,
        archived: Bool
    ) -> [AgentTranscriptRenderBlock] {
        let retainedActivityIDs = Set(turn.allActivities.map(\.id))
        return (turn.summary?.normalizedRecoveryDiagnostics ?? [])
            .filter { !retainedActivityIDs.contains($0.id) }
            .map { diagnostic in
                AgentTranscriptRenderBlock(
                    id: activityBlockID(diagnostic.id, fallback: turn.id),
                    kind: .standaloneNote,
                    turnID: turn.id,
                    retentionTier: turn.retentionTier,
                    rows: [recoveryDiagnosticRow(diagnostic)],
                    isArchived: archived,
                    primaryAnchor: nil,
                    anchorActivityID: diagnostic.id,
                    activityIDs: [diagnostic.id]
                )
            }
    }

    static func estimatedFullBlockCount(for turn: AgentTranscriptTurn, detailedToolTailLimit: Int) -> Int {
        var count = turn.request == nil ? 0 : 1
        var emittedConclusionActivityIDs = Set<UUID>()
        for span in turn.responseSpans {
            count += estimatedFullSpanBlockCount(
                for: span,
                in: turn,
                detailedToolTailLimit: detailedToolTailLimit,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs
            )
        }
        if emittedConclusionActivityIDs.isEmpty, conclusionRow(for: turn) != nil {
            count += 1
        }
        return count
    }

    package static func fullTurnVisibleRowCount(
        for turn: AgentTranscriptTurn,
        detailedToolTailLimit: Int,
        replyPresentation: Bool = false,
        excludingQuiet: Bool = false
    ) -> Int {
        let turn = excludingQuiet ? AgentTranscriptIO.quietLocalProjectionTurn(turn) : turn
        var count = turn.request == nil ? 0 : 1
        let info = replyPresentation ? replyPresentationInfo(in: turn, excludingQuiet: excludingQuiet, detailedToolTailLimit: detailedToolTailLimit) : nil
        let replies = info?.ids ?? [:]
        var emittedConclusionActivityIDs = Set<UUID>()
        for span in turn.responseSpans {
            let replyIDs = replies[span.id] ?? []
            let leafDescriptors = fullSpanLeafDescriptors(
                for: span,
                in: turn,
                emittedConclusionActivityIDs: &emittedConclusionActivityIDs,
                excludingQuiet: excludingQuiet,
                replyIDs: replyIDs,
                replyBuckets: info?.buckets ?? [:],
                toolSlots: info?.toolSlots ?? [:],
                preorderedActivities: info?.orderedBySpan[span.id]
            )
            count += collapsedPresentationMetrics(
                for: leafDescriptors,
                detailedToolTailLimit: detailedToolTailLimit,
                replyPresentation: replyPresentation,
                hasReplyBuckets: !(info?.buckets.isEmpty ?? true),
                protectBufferedNarration: turn.request != nil
            ).visibleRowCount
        }
        if emittedConclusionActivityIDs.isEmpty, conclusionRow(for: turn) != nil {
            count += 1
        }
        return count
    }

    static func estimatedFullSpanBlockCount(
        for span: AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        detailedToolTailLimit: Int,
        emittedConclusionActivityIDs: inout Set<UUID>
    ) -> Int {
        let leafDescriptors = fullSpanLeafDescriptors(
            for: span,
            in: turn,
            emittedConclusionActivityIDs: &emittedConclusionActivityIDs
        )
        return collapsedBlockCount(for: leafDescriptors, detailedToolTailLimit: detailedToolTailLimit)
    }

    static func activitiesInRenderOrder(_ activities: [AgentTranscriptActivity]) -> [AgentTranscriptActivity] {
        guard !activities.isEmpty else { return activities }
        var previousSequence = activities[0].sequenceIndex
        var previousTimestamp = activities[0].timestamp
        for index in activities.indices.dropFirst() {
            let sequence = activities[index].sequenceIndex, timestamp = activities[index].timestamp
            if sequence < previousSequence || (sequence == previousSequence && timestamp < previousTimestamp) {
                let keys = activities.indices.map { (index: $0, sequence: activities[$0].sequenceIndex, timestamp: activities[$0].timestamp) }
                return keys.sorted { lhs, rhs in
                    if lhs.sequence != rhs.sequence { return lhs.sequence < rhs.sequence }
                    if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
                    return lhs.index < rhs.index
                }.map { activities[$0.index] }
            }
            previousSequence = sequence
            previousTimestamp = timestamp
        }
        return activities
    }

    /// Internal for tests; production callers stay inside this enum.
    package static func fullSpanLeafBlockKinds(
        for span: AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        emittedConclusionActivityIDs: inout Set<UUID>,
        excludingQuiet: Bool = false
    ) -> [AgentTranscriptRenderBlockKind] {
        let orderedActivities = activitiesInRenderOrder(span.activities)
        var kinds: [AgentTranscriptRenderBlockKind] = []
        var leafIsCompanion: [Bool] = []
        var currentToolExecutionID: String?
        var emittedToolExecutionKeys = Set<String>()
        visitProjectionActivities(orderedActivities, in: turn, excludingQuiet: excludingQuiet) { activity, classification in
            switch classification {
            case .conclusion:
                currentToolExecutionID = nil
                if emittedConclusionActivityIDs.insert(activity.id).inserted {
                    kinds.append(.conclusion)
                    leafIsCompanion.append(false)
                }
            case .standaloneTool:
                let stableExecutionID = activity.toolExecution?.stableExecutionID
                if currentToolExecutionID != stableExecutionID {
                    kinds.append(.standaloneTool)
                    leafIsCompanion.append(isComputerUseCompanionLeaf(
                        firstActivity: activity,
                        stableExecutionID: stableExecutionID,
                        emittedToolExecutionKeys: &emittedToolExecutionKeys
                    ))
                    currentToolExecutionID = stableExecutionID
                }
            case .standaloneAssistant:
                currentToolExecutionID = nil
                kinds.append(.standaloneAssistant)
                leafIsCompanion.append(false)
            case .standaloneNote:
                currentToolExecutionID = nil
                kinds.append(.standaloneNote)
                leafIsCompanion.append(false)
            }
        }
        return mergedComputerUseCompanionLeafKinds(kinds, isCompanionLeaf: leafIsCompanion)
    }

    /// Internal for tests; production callers stay inside this enum.
    package static func fullSpanLeafDescriptors(
        for span: AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        emittedConclusionActivityIDs: inout Set<UUID>,
        excludingQuiet: Bool = false,
        replyIDs: Set<UUID> = [],
        replyBuckets: [UUID: Int] = [:],
        toolSlots: [UUID: Int] = [:],
        preorderedActivities: [AgentTranscriptActivity]? = nil
    ) -> [CollapsibleLeafDescriptor] {
        let orderedActivities = preorderedActivities ?? activitiesInRenderOrder(span.activities)
        var descriptors: [CollapsibleLeafDescriptor] = []
        var leafIsCompanion: [Bool] = []
        var currentToolExecutionID: String?
        var currentToolRowCount = 0
        var currentToolReplyBucket = 0
        var currentToolSlot: Int?
        var currentToolIsCompanion = false
        var emittedToolExecutionKeys = Set<String>()

        func flushStandaloneToolDescriptor() {
            guard currentToolRowCount > 0 else { return }
            descriptors.append(.init(kind: .standaloneTool, rowCount: currentToolRowCount, replyBucket: currentToolReplyBucket, toolSlot: currentToolSlot))
            leafIsCompanion.append(currentToolIsCompanion)
            currentToolExecutionID = nil
            currentToolRowCount = 0
            currentToolIsCompanion = false
        }

        visitProjectionActivities(orderedActivities, in: turn, excludingQuiet: excludingQuiet) { activity, classification in
            switch classification {
            case .conclusion:
                flushStandaloneToolDescriptor()
                if emittedConclusionActivityIDs.insert(activity.id).inserted {
                    descriptors.append(.init(kind: .conclusion, rowCount: 1))
                    leafIsCompanion.append(false)
                }
            case .standaloneTool:
                let stableExecutionID = activity.toolExecution?.stableExecutionID
                if currentToolRowCount > 0,
                   currentToolExecutionID == stableExecutionID,
                   currentToolReplyBucket == (replyBuckets[activity.id] ?? 0)
                {
                    currentToolRowCount += 1
                } else {
                    flushStandaloneToolDescriptor()
                    currentToolExecutionID = stableExecutionID
                    currentToolReplyBucket = replyBuckets[activity.id] ?? 0
                    currentToolSlot = toolSlots[activity.id]
                    currentToolRowCount = 1
                    currentToolIsCompanion = isComputerUseCompanionLeaf(
                        firstActivity: activity,
                        stableExecutionID: stableExecutionID,
                        emittedToolExecutionKeys: &emittedToolExecutionKeys
                    )
                }
            case .standaloneAssistant:
                flushStandaloneToolDescriptor()
                descriptors.append(.init(
                    kind: .standaloneAssistant,
                    rowCount: 1,
                    isReply: replyIDs.contains(activity.id),
                    replyBucket: replyBuckets[activity.id] ?? 0,
                    activityID: activity.id
                ))
                leafIsCompanion.append(false)
            case .standaloneNote:
                flushStandaloneToolDescriptor()
                descriptors.append(.init(
                    kind: .standaloneNote,
                    rowCount: 1,
                    containsProgressNote: activity.itemKind == .thinking,
                    replyBucket: replyBuckets[activity.id] ?? 0
                ))
                leafIsCompanion.append(false)
            }
        }

        flushStandaloneToolDescriptor()
        return mergedComputerUseCompanionLeafDescriptors(descriptors, isCompanionLeaf: leafIsCompanion, useReplyBuckets: !replyBuckets.isEmpty)
    }

    /// A tool leaf joins a companion run only when its first activity is qualified with
    /// the reserved companion server and the execution has not already been emitted in
    /// an earlier leaf. A continuation fragment split by a boundary stays standalone,
    /// so one logical call can never be counted in two places.
    static func isComputerUseCompanionLeaf(
        firstActivity: AgentTranscriptActivity,
        stableExecutionID: String?,
        emittedToolExecutionKeys: inout Set<String>
    ) -> Bool {
        let executionKey = stableExecutionID ?? "\u{0}activity:\(firstActivity.id.uuidString)"
        let isFirstExecutionLeaf = emittedToolExecutionKeys.insert(executionKey).inserted
        return isFirstExecutionLeaf
            && RepoPromptToolNameResolver.isComputerUseCompanionToolName(firstActivity.toolExecution?.toolName)
    }

    /// One merge mechanic shared by the block, kind, and descriptor projections so all
    /// three collapse the same runs: each run of >= 2 consecutive companion-flagged
    /// leaves becomes one leaf produced by `makeCluster`. Singletons stay untouched.
    static func mergedComputerUseCompanionLeaves<Leaf>(
        _ leaves: [Leaf],
        isCompanionLeaf: [Bool],
        replyBuckets: [Int] = [],
        onUnmergedLeaf: ((Int, Int) -> Void)? = nil,
        makeCluster: (ArraySlice<Leaf>) -> Leaf
    ) -> [Leaf] {
        precondition(leaves.count == isCompanionLeaf.count)
        var mergeByStart: [Int: Int] = [:]
        var index = 0
        var outputIndex = 0
        while index < isCompanionLeaf.count {
            guard isCompanionLeaf[index] else {
                onUnmergedLeaf?(index, outputIndex)
                outputIndex += 1
                index += 1
                continue
            }
            var end = index + 1
            while end < isCompanionLeaf.count, isCompanionLeaf[end],
                  replyBuckets.isEmpty || replyBuckets[end] == replyBuckets[index]
            {
                end += 1
            }
            if end - index >= 2 {
                mergeByStart[index] = end - index
            }
            outputIndex += 1
            index = end
        }
        guard !mergeByStart.isEmpty else { return leaves }
        var merged: [Leaf] = []
        merged.reserveCapacity(leaves.count)
        index = 0
        while index < leaves.count {
            if let length = mergeByStart[index] {
                merged.append(makeCluster(leaves[index ..< index + length]))
                index += length
            } else {
                merged.append(leaves[index])
                index += 1
            }
        }
        return merged
    }

    /// Consecutive companion executions collapse into one expandable activity cluster.
    static func mergeComputerUseCompanionToolBlocks(
        in blocks: [AgentTranscriptRenderBlock],
        leafIsCompanion: [Bool],
        turn: AgentTranscriptTurn,
        spanID: UUID,
        archived: Bool,
        context: AgentTranscriptProjectionBuildContext
    ) -> [AgentTranscriptRenderBlock] {
        var conclusionsBefore = 0
        return mergedComputerUseCompanionLeaves(
            blocks,
            isCompanionLeaf: leafIsCompanion,
            replyBuckets: context.activityReplyBuckets.isEmpty ? [] : blocks.map { $0.activityIDs.first.flatMap { context.activityReplyBuckets[$0] } ?? 0 },
            onUnmergedLeaf: { sourceIndex, outputIndex in
                let block = blocks[sourceIndex]
                if block.kind == .conclusion {
                    if context.replyPresentation { context.spanConclusionCuts.append((outputIndex - conclusionsBefore, block)) }
                    conclusionsBefore += 1
                }
                if context.replyPresentation, block.kind == .standaloneAssistant,
                   let id = block.activityIDs.first, context.spanReplyIDs.contains(id)
                {
                    context.spanReplyIndices.append(outputIndex - conclusionsBefore)
                }
            }
        ) { childBlocks in
            activityClusterBlock(
                for: Array(childBlocks),
                turn: turn,
                spanID: spanID,
                archived: archived,
                context: context,
                isComputerUseCompanionRun: true
            )
        }
    }

    /// Kind-path mirror of `mergeComputerUseCompanionToolBlocks` so tool-tail budgeting
    /// counts the same collapsed runs the renderer emits.
    static func mergedComputerUseCompanionLeafKinds(
        _ kinds: [AgentTranscriptRenderBlockKind],
        isCompanionLeaf: [Bool]
    ) -> [AgentTranscriptRenderBlockKind] {
        mergedComputerUseCompanionLeaves(kinds, isCompanionLeaf: isCompanionLeaf) { _ in .activityCluster }
    }

    /// Descriptor-path mirror: a merged cluster presents one row, matching
    /// `presentedItemCount(for:)` for `.activityCluster`.
    static func mergedComputerUseCompanionLeafDescriptors(
        _ descriptors: [CollapsibleLeafDescriptor],
        isCompanionLeaf: [Bool],
        useReplyBuckets: Bool = false
    ) -> [CollapsibleLeafDescriptor] {
        mergedComputerUseCompanionLeaves(descriptors, isCompanionLeaf: isCompanionLeaf, replyBuckets: useReplyBuckets ? descriptors.map(\.replyBucket) : []) { children in
            .init(kind: .activityCluster, rowCount: 1, replyBucket: children.first?.replyBucket ?? 0, toolSlot: children.first?.toolSlot)
        }
    }

    static func collapsedBlockCount(
        for leafDescriptors: [CollapsibleLeafDescriptor],
        detailedToolTailLimit: Int
    ) -> Int {
        collapsedPresentationMetrics(
            for: leafDescriptors,
            detailedToolTailLimit: detailedToolTailLimit
        ).visibleBlockCount
    }

    static func collapsedVisibleRowCount(
        for leafDescriptors: [CollapsibleLeafDescriptor],
        detailedToolTailLimit: Int
    ) -> Int {
        collapsedPresentationMetrics(
            for: leafDescriptors,
            detailedToolTailLimit: detailedToolTailLimit
        ).visibleRowCount
    }

    struct CollapsedPresentationMetrics {
        let visibleBlockCount: Int
        let visibleRowCount: Int
    }

    static func collapsedPresentationMetrics(
        for leafDescriptors: [CollapsibleLeafDescriptor],
        detailedToolTailLimit: Int,
        replyPresentation: Bool = false,
        hasReplyBuckets: Bool = false,
        protectBufferedNarration: Bool = true
    ) -> CollapsedPresentationMetrics {
        var conclusionBlockCount = 0
        var conclusionRowCount = 0
        var conclusionCuts: [Int] = []
        var contentDescriptors: [CollapsibleLeafDescriptor] = []
        for descriptor in leafDescriptors {
            if descriptor.kind == .conclusion {
                conclusionBlockCount += 1
                conclusionRowCount += descriptor.rowCount
                if replyPresentation { conclusionCuts.append(contentDescriptors.count) }
            } else {
                contentDescriptors.append(descriptor)
            }
        }
        var toolIndices: [Int] = []
        var lastSlot: Int?
        for index in contentDescriptors.indices {
            let descriptor = contentDescriptors[index]
            guard descriptor.kind == .standaloneTool || descriptor.kind == .activityCluster else { continue }
            if descriptor.toolSlot == nil || descriptor.toolSlot != lastSlot { toolIndices.append(index) }
            lastSlot = descriptor.toolSlot
        }
        guard !toolIndices.isEmpty else {
            return .init(
                visibleBlockCount: contentDescriptors.count + conclusionBlockCount,
                visibleRowCount: contentDescriptors.reduce(0) { $0 + $1.rowCount } + conclusionRowCount
            )
        }

        let detailedStartIndex: Int
        if detailedToolTailLimit <= 0 {
            detailedStartIndex = contentDescriptors.count
        } else {
            guard toolIndices.count > detailedToolTailLimit else {
                return .init(
                    visibleBlockCount: contentDescriptors.count + conclusionBlockCount,
                    visibleRowCount: contentDescriptors.reduce(0) { $0 + $1.rowCount } + conclusionRowCount
                )
            }
            let firstKeptToolIndex = toolIndices[toolIndices.count - detailedToolTailLimit]
            var computedDetailedStartIndex = firstKeptToolIndex
            while computedDetailedStartIndex > 0 {
                let previousDescriptor = contentDescriptors[computedDetailedStartIndex - 1]
                if previousDescriptor.kind == .standaloneTool || previousDescriptor.kind == .activityCluster {
                    break
                }
                computedDetailedStartIndex -= 1
            }
            detailedStartIndex = computedDetailedStartIndex
        }

        let collapsedPrefix = contentDescriptors.prefix(detailedStartIndex)
        let detailedSuffix = contentDescriptors.dropFirst(detailedStartIndex)
        guard !collapsedPrefix.isEmpty else {
            return .init(
                visibleBlockCount: contentDescriptors.count + conclusionBlockCount,
                visibleRowCount: contentDescriptors.reduce(0) { $0 + $1.rowCount } + conclusionRowCount
            )
        }

        let bufferedLeadingDescriptor = shouldBufferLeadingAssistant(in: collapsedPrefix)
            ? collapsedPrefix.first
            : nil
        let groupedPrefix = bufferedLeadingDescriptor == nil ? collapsedPrefix : collapsedPrefix.dropFirst()
        var breaks = hasReplyBuckets ? Array(collapsedPrefix.indices.dropFirst().filter { collapsedPrefix[$0 - 1].replyBucket != collapsedPrefix[$0].replyBucket }) : []
        if replyPresentation { breaks.append(contentsOf: conclusionCuts.filter { $0 > 0 && $0 < collapsedPrefix.count }) }
        if bufferedLeadingDescriptor != nil, !protectBufferedNarration || bufferedLeadingDescriptor?.isReply == true, !conclusionCuts.contains(1) {
            breaks.removeAll { $0 == 1 }
        }
        breaks = Array(Set(breaks)).sorted()
        if replyPresentation, !breaks.isEmpty || groupedPrefix.contains(where: \.isReply) || (protectBufferedNarration && bufferedLeadingDescriptor != nil && bufferedLeadingDescriptor?.isReply == false) {
            let descriptors = Array(collapsedPrefix)
            var replies = descriptors.indices.filter { descriptors[$0].isReply }
            if !protectBufferedNarration, bufferedLeadingDescriptor != nil, replies.first != 0 { replies.insert(0, at: 0) }
            let plan = AgentTranscriptReplySplitPlan(
                leafCount: descriptors.count,
                replyIndices: replies,
                breakIndices: breaks
            )
            var prefixBlocks = 0
            var prefixRows = 0
            for segment in plan.segments {
                prefixBlocks += 1
                switch segment {
                case .group: prefixRows += 1
                case let .reply(index): prefixRows += descriptors[index].rowCount
                }
            }
            return .init(
                visibleBlockCount: prefixBlocks + detailedSuffix.count + conclusionBlockCount,
                visibleRowCount: prefixRows + detailedSuffix.reduce(0) { $0 + $1.rowCount } + conclusionRowCount
            )
        }
        return .init(
            visibleBlockCount: 1 + (bufferedLeadingDescriptor == nil ? 0 : 1) + detailedSuffix.count + conclusionBlockCount,
            visibleRowCount: 1
                + (bufferedLeadingDescriptor?.rowCount ?? 0)
                + detailedSuffix.reduce(0) { $0 + $1.rowCount }
                + conclusionRowCount
        )
    }

    static func filteredRowAnchorIndex(
        _ index: [UUID: AgentTranscriptAnchor],
        retaining rowIDs: Set<UUID>
    ) -> [UUID: AgentTranscriptAnchor] {
        guard !index.isEmpty, !rowIDs.isEmpty else { return [:] }
        return index.filter { rowIDs.contains($0.key) }
    }

    static func filteredAnchorBlockIndex(
        _ index: [AgentTranscriptAnchor: String],
        retaining blockIDs: Set<String>
    ) -> [AgentTranscriptAnchor: String] {
        guard !index.isEmpty, !blockIDs.isEmpty else { return [:] }
        return index.filter { blockIDs.contains($0.value) }
    }

    static func presentedItemCount(for blocks: [AgentTranscriptRenderBlock]) -> Int {
        blocks.reduce(0) { partial, block in
            partial + presentedItemCount(for: block)
        }
    }

    static func presentedItemCount(for block: AgentTranscriptRenderBlock) -> Int {
        switch block.kind {
        case .activityCluster, .groupedHistory, .collapsedHistoryRange:
            1
        case .request, .standaloneAssistant, .standaloneTool, .standaloneNote, .middleSummary, .conclusion:
            block.rows.count
        }
    }

    static func shouldBufferLeadingAssistant(
        in collapsedPrefix: [AgentTranscriptRenderBlock]
    ) -> Bool {
        guard let firstCollapsed = collapsedPrefix.first,
              firstCollapsed.kind == .standaloneAssistant
        else {
            return false
        }
        return !collapsedPrefix.dropFirst().contains { block in
            block.kind == .standaloneNote && block.rows.contains(where: { $0.kind == .thinking })
        }
    }

    static func shouldBufferLeadingAssistant(
        in collapsedPrefix: ArraySlice<CollapsibleLeafDescriptor>
    ) -> Bool {
        guard let firstCollapsed = collapsedPrefix.first,
              firstCollapsed.kind == .standaloneAssistant
        else {
            return false
        }
        return !collapsedPrefix.dropFirst().contains(where: \.containsProgressNote)
    }

    static func groupedHistoryCollapsePlan(
        in leafBlocks: [AgentTranscriptRenderBlock],
        spanID: UUID,
        detailedToolTailLimit: Int,
        toolSlots: [UUID: Int] = [:]
    ) -> GroupedHistoryCollapsePlan? {
        let conclusionBlocks = leafBlocks.filter { $0.kind == .conclusion }
        let contentBlocks = leafBlocks.filter { $0.kind != .conclusion }
        var toolIndices: [Int] = []
        var lastSlot: Int?
        for index in contentBlocks.indices {
            let block = contentBlocks[index]
            guard block.kind == .standaloneTool || block.kind == .activityCluster else { continue }
            let slot = block.activityIDs.first.flatMap { toolSlots[$0] }
            if slot == nil || slot != lastSlot { toolIndices.append(index) }
            lastSlot = slot
        }
        guard !toolIndices.isEmpty else { return nil }

        let collapsedPrefix: [AgentTranscriptRenderBlock]
        let detailedSuffix: [AgentTranscriptRenderBlock]
        if detailedToolTailLimit <= 0 {
            collapsedPrefix = contentBlocks
            detailedSuffix = []
        } else {
            guard toolIndices.count > detailedToolTailLimit else { return nil }
            let firstKeptToolIndex = toolIndices[toolIndices.count - detailedToolTailLimit]
            var detailedStartIndex = firstKeptToolIndex
            while detailedStartIndex > 0 {
                let previousBlock = contentBlocks[detailedStartIndex - 1]
                if previousBlock.kind == .standaloneTool
                    || previousBlock.kind == .activityCluster
                    || previousBlock.spanID != spanID
                {
                    break
                }
                detailedStartIndex -= 1
            }
            collapsedPrefix = Array(contentBlocks.prefix(detailedStartIndex))
            detailedSuffix = Array(contentBlocks.dropFirst(detailedStartIndex))
        }
        guard !collapsedPrefix.isEmpty else { return nil }

        let bufferedLeadingAssistant: AgentTranscriptRenderBlock?
        let groupedPrefix: [AgentTranscriptRenderBlock]
        if shouldBufferLeadingAssistant(in: collapsedPrefix),
           let firstCollapsed = collapsedPrefix.first
        {
            bufferedLeadingAssistant = firstCollapsed
            groupedPrefix = Array(collapsedPrefix.dropFirst())
        } else {
            bufferedLeadingAssistant = nil
            groupedPrefix = collapsedPrefix
        }
        guard !groupedPrefix.isEmpty else { return nil }

        return GroupedHistoryCollapsePlan(
            contentBlocks: contentBlocks,
            conclusionBlocks: conclusionBlocks,
            collapsedPrefix: collapsedPrefix,
            groupedPrefix: groupedPrefix,
            detailedSuffix: detailedSuffix,
            bufferedLeadingAssistant: bufferedLeadingAssistant,
            collapseDigest: groupedHistoryCollapseDigest(
                for: collapsedPrefix,
                detailedToolTailLimit: detailedToolTailLimit
            )
        )
    }

    static func groupedHistoryCollapseDigest(
        for collapsedPrefix: [AgentTranscriptRenderBlock],
        detailedToolTailLimit: Int
    ) -> String {
        let blockSignature = collapsedPrefix.map { block in
            let activityIDs = block.activityIDs.map { $0.uuidString.lowercased() }.joined(separator: ",")
            return "\(block.kind.rawValue)|\(block.id)|\(activityIDs)"
        }.joined(separator: ";")
        return "tail:\(detailedToolTailLimit)#\(blockSignature)"
    }

    static func requestBlockID(_ requestID: UUID) -> String {
        "block-\(requestID.uuidString.lowercased())"
    }

    static func requestAnchor(for turnID: UUID) -> AgentTranscriptAnchor {
        .request(turnID: turnID)
    }

    static func summaryAnchor(for turnID: UUID) -> AgentTranscriptAnchor {
        .summary(turnID: turnID)
    }

    static func groupedHistoryAnchor(for turnID: UUID, spanID: UUID) -> AgentTranscriptAnchor {
        .groupedHistory(turnID: turnID, spanID: spanID)
    }

    static func activityAnchor(for activityID: UUID, turnID: UUID, spanID: UUID) -> AgentTranscriptAnchor {
        .activity(turnID: turnID, spanID: spanID, activityID: activityID)
    }

    static func conclusionAnchor(for activityID: UUID, turnID: UUID) -> AgentTranscriptAnchor {
        .conclusion(turnID: turnID, activityID: activityID)
    }

    static func semanticAnchor(for activityID: UUID, in turn: AgentTranscriptTurn, spanID: UUID) -> AgentTranscriptAnchor {
        if activityID == turn.conclusionActivityID {
            return conclusionAnchor(for: activityID, turnID: turn.id)
        }
        return activityAnchor(for: activityID, turnID: turn.id, spanID: spanID)
    }

    static func activityBlockID(_ activityID: UUID?, fallback turnID: UUID) -> String {
        "block-\((activityID ?? turnID).uuidString.lowercased())"
    }

    static func groupedHistoryBlockID(turnID: UUID, spanID: UUID) -> String {
        "grouped-history:\(turnID.uuidString.lowercased()):\(spanID.uuidString.lowercased())"
    }

    static func summaryBlockID(_ summaryID: UUID) -> String {
        "block-\(summaryID.uuidString.lowercased())"
    }
}
