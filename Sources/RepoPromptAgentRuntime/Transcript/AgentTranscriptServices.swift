import CryptoKit
import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package enum AgentTranscriptIO {
    static let hiddenTranscriptToolNames: Set<String> = [
        "wait_for_next_user_instruction",
        "share_thoughts",
        "set_status"
    ]

    static func logHandoffDebug(_ message: @autoclosure () -> String) {
        #if DEBUG
            print("[HandoffExport] \(message())")
        #endif
    }

    package static func shouldHideToolFromTranscript(_ name: String?) -> Bool {
        guard let name else { return false }
        return hiddenTranscriptToolNames.contains(AgentTranscriptToolNormalizer.normalizedToolName(name) ?? "")
    }

    package static func shouldIncludeLegacyItem(
        _ item: AgentChatItem,
        policy: AgentTranscriptImportPolicy = .canonical
    ) -> Bool {
        if policy.hideAlwaysHiddenTools,
           item.kind == .toolCall || item.kind == .toolResult,
           shouldHideToolFromTranscript(item.toolName)
        {
            return false
        }
        if policy.hidePendingQuestionToolCall,
           item.kind == .toolCall,
           RepoPromptToolNameResolver.isRepoPromptAskUserToolName(item.toolName)
        {
            return false
        }
        return true
    }

    package static func filteredLegacyItems(
        _ items: [AgentChatItem],
        policy: AgentTranscriptImportPolicy = .canonical
    ) -> [AgentChatItem] {
        items.filter { shouldIncludeLegacyItem($0, policy: policy) }
    }

    package static func containsExcludedLegacyItems(
        _ items: [AgentChatItem],
        policy: AgentTranscriptImportPolicy = .canonical
    ) -> Bool {
        items.contains { !shouldIncludeLegacyItem($0, policy: policy) }
    }

    package static func containsRowsExcludedByPolicy(
        in transcript: AgentTranscript,
        policy: AgentTranscriptImportPolicy = .canonical
    ) -> Bool {
        flattenFullTranscript(transcript).contains { !shouldIncludeLegacyItem($0, policy: policy) }
    }

    package static func buildTranscript(
        from items: [AgentChatItem],
        terminalState: AgentSessionRunState? = nil,
        nextSequenceIndex: Int? = nil,
        policy: AgentTranscriptImportPolicy = .canonical,
        compact: Bool = true,
        protection: AgentTranscriptProjectionProtection = .none,
        quietLocalBaselines: [UUID: AgentTranscriptQuietLocalTurn] = [:],
        includeSummaries: Bool = true
    ) -> AgentTranscript {
        let transcript = importLegacyItems(
            filteredLegacyItems(items, policy: policy),
            terminalState: terminalState,
            nextSequenceIndex: nextSequenceIndex,
            quietLocalBaselines: quietLocalBaselines,
            includeSummaries: includeSummaries
        )
        return compact ? AgentTranscriptCompactor.compact(transcript, protection: protection) : transcript
    }

    /// Stage only the current final source unit, before any grouping/counting/anchor work.
    /// The returned value is display input only; the caller retains the canonical transcript.
    package static func stagingQuietCandidate(
        _ candidate: AgentRunQuietDisplayCandidate?, in transcript: AgentTranscript
    ) -> AgentTranscript {
        guard let candidate, let index = transcript.turns.indices.last,
              transcript.turns[index].id == candidate.turnID,
              transcript.turns[index].retentionTier == .full else { return transcript }
        var local = transcript
        for spanIndex in local.turns[index].responseSpans.indices {
            local.turns[index].responseSpans[spanIndex].activities.removeAll {
                $0.sequenceIndex >= candidate.startKey && ($0.itemKind != .system || $0.id == candidate.wakeID)
            }
            local.turns[index].responseSpans[spanIndex].fullRenderGroupedHistoryCache = nil
        }
        local.turns[index].summary = candidate.local.summary
        local.turns[index].quietLocal = candidate.local
        local.turns[index].conclusionActivityID = candidate.local.conclusionActivityID
        local.turns[index].completedAt = candidate.local.completedAt
        local.turns[index].terminalState = .completed
        return local
    }

    /// A shallow view at the existing projection boundary. Activities stay canonical; the
    /// leaf/descriptor passes exclude certified members while doing their normal work.
    static func quietLocalProjectionTurn(_ turn: AgentTranscriptTurn) -> AgentTranscriptTurn {
        guard let baseline = turn.quietLocal else { return turn }
        // Retention keeps the canonical conclusion. If it differs from the local anchor,
        // its own certificate must still be present; damaged metadata cannot hide that row.
        // Full source is handled in the existing leaf passes, without another history scan.
        var retainedConclusionIsCertified = turn.retentionTier == .full || turn.conclusionActivityID == nil
            || turn.conclusionActivityID == baseline.conclusionActivityID
        var localConclusionIsRenderable = turn.retentionTier == .full || baseline.conclusionActivityID == nil
            || AgentDisplayableText.hasDisplayableBody(baseline.summary?.conclusionText ?? "")
            || AgentDisplayableText.hasDisplayableBody(baseline.summary?.compactConclusionText ?? "")
        // Use the same retained-activity inspection for both the canonical witness and
        // an ordinary conclusion whose text is still retained. Full turns do not scan.
        if !retainedConclusionIsCertified || !localConclusionIsRenderable {
            activityInspection: for span in turn.responseSpans {
                for activity in span.activities {
                    if activity.id == turn.conclusionActivityID, activity.quietCheckInWakeID != nil {
                        retainedConclusionIsCertified = true
                    }
                    if activity.id == baseline.conclusionActivityID, AgentDisplayableText.hasDisplayableBody(activity.text) {
                        localConclusionIsRenderable = true
                    }
                    if retainedConclusionIsCertified, localConclusionIsRenderable {
                        break activityInspection
                    }
                }
            }
        }
        let complete = retainedConclusionIsCertified && localConclusionIsRenderable && baseline.completedAt != nil && (
            turn.retentionTier == .full ||
                (baseline.summary != nil && (turn.retentionTier == .archived || turn.responseSpans.allSatisfy { $0.quietLocal != nil }))
        )
        guard complete else {
            var ordinary = turn
            ordinary.quietLocal = nil
            return ordinary
        }
        var local = turn
        // Saved certification excludes the canonical quiet conclusion even while a
        // successor is active or not yet qualified. Do not complete that active turn.
        local.conclusionActivityID = baseline.conclusionActivityID
        if turn.isCompleted {
            local.completedAt = baseline.completedAt
        }
        local.summary = baseline.summary
        return local
    }

    #if DEBUG
        /// Inject only the already-established ordinary baseline. No classification/lifecycle is faked.
        package static func test_installQuietLocalBaseline(
            _ ordinaryTurn: AgentTranscriptTurn, in transcript: inout AgentTranscript
        ) {
            guard let index = transcript.turns.firstIndex(where: { $0.id == ordinaryTurn.id }) else {
                preconditionFailure("The exact ordinary turn must still be retained")
            }
            transcript.turns[index].quietLocal = AgentTranscriptQuietLocalTurn(
                summary: nil,
                conclusionActivityID: ordinaryTurn.conclusionActivityID,
                completedAt: ordinaryTurn.completedAt
            )
        }
    #endif

    static func quietLocalBaselines(in transcript: AgentTranscript) -> [UUID: AgentTranscriptQuietLocalTurn] {
        Dictionary(transcript.turns.compactMap { turn in
            guard turn.retentionTier == .full, let baseline = turn.quietLocal,
                  baseline.completedAt != nil else { return nil }
            return (turn.id, baseline)
        }, uniquingKeysWith: { _, _ in AgentTranscriptQuietLocalTurn(summary: nil, conclusionActivityID: nil, completedAt: nil) })
    }

    package static func runtimeNormalizedTranscript(
        _ transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> AgentTranscript {
        AgentTranscriptCompactor.compact(transcript, protection: protection)
    }

    package static func persistedTranscript(
        _ transcript: AgentTranscript,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> AgentTranscript {
        AgentTranscriptPolicyPipeline.persistedTranscript(
            from: transcript,
            protection: protection
        ).transcript
    }

    package static func normalizedTranscript(_ transcript: AgentTranscript) -> AgentTranscript {
        AgentTranscriptDurableFrontierSupport.normalizedTranscript(transcript)
    }

    package static func workingSourceItems(from transcript: AgentTranscript) -> [AgentChatItem] {
        workingSourceItems(from: transcript, preservingLiveInputFrom: [])
    }

    package static func workingSourceItems(
        from transcript: AgentTranscript, preservingLiveInputFrom liveItems: [AgentChatItem]
    ) -> [AgentChatItem] {
        workingSourceItemsWithRepairStatus(from: transcript, preservingLiveInputFrom: liveItems).items
    }

    package static func workingSourceItemsWithRepairStatus(
        from transcript: AgentTranscript, preservingLiveInputFrom liveItems: [AgentChatItem] = []
    ) -> (items: [AgentChatItem], didRepair: Bool) {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
        #endif
        let rows = transcript.turns
            .filter { $0.retentionTier == .full }
            .flatMap(fullRows)
            .sorted { lhs, rhs in
                if lhs.sequenceIndex == rhs.sequenceIndex {
                    return lhs.timestamp < rhs.timestamp
                }
                return lhs.sequenceIndex < rhs.sequenceIndex
            }
        // A derived request anchor deliberately omits execution text. Rebuilding the live
        // suffix must preserve that text for the exact request (including ACP interrupt replay).
        // The value is never sourced from the archive or copied to a rekeyed or edited request.
        let liveRequests = Dictionary(
            liveItems.lazy.filter { $0.kind == .user && $0.dispatchedProviderText != nil }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let repair = AgentSourceItemIDRepair.repairDuplicateIDs(in: rows)
        if repair.didRepair {
            AgentSourceItemIDRepair.logDiagnostics(repair.diagnostics, context: "working_source_items")
        }
        var repairedRows = repair.items
        if !liveRequests.isEmpty {
            for index in repairedRows.indices {
                let row = repairedRows[index]
                guard let live = liveRequests[row.id],
                      AgentTranscriptRequestAnchor(from: row) == AgentTranscriptRequestAnchor(from: live)
                else { continue }
                repairedRows[index].dispatchedProviderText = live.dispatchedProviderText
            }
        }
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                AgentTranscriptDebugInstrumentation.emitWorkingSourceItems(.init(
                    transcriptTurnCount: transcript.turns.count,
                    fullTurnCount: transcript.turns.count(where: { $0.retentionTier == .full }),
                    itemCount: repairedRows.count,
                    durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                ))
            }
        #endif
        return (repairedRows, repair.didRepair)
    }

    #if DEBUG
        static func workingSourceItemCountWithoutProjection(from transcript: AgentTranscript) -> Int {
            transcript.turns.reduce(into: 0) { partial, turn in
                guard turn.retentionTier == .full else { return }
                if turn.request != nil {
                    partial += 1
                }
                partial += turn.allActivities.count
            }
        }

        static func retentionTierWorseningCounts(
            from oldTranscript: AgentTranscript,
            to newTranscript: AgentTranscript
        ) -> (all: Int, legacyNonFull: Int) {
            // Use uniquingKeysWith to tolerate duplicate turn IDs without crashing; keep first.
            let newTierByTurnID = Dictionary(newTranscript.turns.map { ($0.id, $0.retentionTier) }, uniquingKeysWith: { first, _ in first })
            var all = 0
            var legacyNonFull = 0
            for turn in oldTranscript.turns {
                guard let newTier = newTierByTurnID[turn.id],
                      retentionWorseningRank(newTier) > retentionWorseningRank(turn.retentionTier)
                else {
                    continue
                }
                all += 1
                if turn.retentionTier != .full {
                    legacyNonFull += 1
                }
            }
            return (all, legacyNonFull)
        }

        static func retentionWorseningRank(_ tier: AgentTranscriptRetentionTier) -> Int {
            switch tier {
            case .full:
                0
            case .condensed:
                1
            case .summary:
                2
            case .archived:
                3
            }
        }
    #endif

    package static func fullDetailTurnEnvelopeChanged(
        from oldTranscript: AgentTranscript,
        to newTranscript: AgentTranscript
    ) -> Bool {
        let oldFullTurnIDs = oldTranscript.turns.lazy
            .filter { $0.retentionTier == .full }
            .map(\.id)
        let newFullTurnIDs = newTranscript.turns.lazy
            .filter { $0.retentionTier == .full }
            .map(\.id)
        return !oldFullTurnIDs.elementsEqual(newFullTurnIDs)
    }

    static func compactedPrefixTurns(in transcript: AgentTranscript) -> [AgentTranscriptTurn] {
        Array(transcript.turns.prefix { $0.retentionTier != .full })
    }

    static func workingDetailTranscript(from transcript: AgentTranscript) -> AgentTranscript {
        AgentTranscript(
            version: transcript.version,
            turns: transcript.turns.filter { $0.retentionTier == .full },
            nextSequenceIndex: transcript.nextSequenceIndex,
            compactionFrontier: nil
        )
    }

    static func transcriptByReplacingWorkingTurns(
        in transcript: AgentTranscript,
        with workingTranscript: AgentTranscript,
        nextSequenceIndex: Int? = nil
    ) -> AgentTranscript {
        var remainingWorkingTurns = workingTranscript.turns
        var mergedTurns: [AgentTranscriptTurn] = []
        mergedTurns.reserveCapacity(max(transcript.turns.count, workingTranscript.turns.count))

        for turn in transcript.turns {
            guard turn.retentionTier == .full else {
                mergedTurns.append(turn)
                continue
            }
            if let matchedIndex = remainingWorkingTurns.firstIndex(where: { $0.id == turn.id }) {
                let replacement = remainingWorkingTurns.remove(at: matchedIndex)
                mergedTurns.append(replacement)
            } else if !remainingWorkingTurns.isEmpty {
                mergedTurns.append(remainingWorkingTurns.removeFirst())
            } else {
                mergedTurns.append(turn)
            }
        }
        mergedTurns.append(contentsOf: remainingWorkingTurns)
        return AgentTranscript(
            version: max(transcript.version, workingTranscript.version),
            turns: mergedTurns,
            nextSequenceIndex: nextSequenceIndex ?? workingTranscript.nextSequenceIndex,
            compactionFrontier: nil
        )
    }

    package static func rebuiltTranscriptPreservingCompactedPrefix(
        existingTranscript: AgentTranscript,
        workingItems: [AgentChatItem],
        earliestChangedIndex: Int? = nil,
        terminalState: AgentSessionRunState? = nil,
        nextSequenceIndex: Int? = nil,
        policy: AgentTranscriptImportPolicy = .canonical,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> AgentTranscript {
        rebuiltTranscriptPreservingCompactedPrefixWithStatus(
            existingTranscript: existingTranscript,
            workingItems: workingItems,
            earliestChangedIndex: earliestChangedIndex,
            terminalState: terminalState,
            nextSequenceIndex: nextSequenceIndex,
            policy: policy,
            protection: protection
        ).transcript
    }

    package static func rebuiltTranscriptPreservingCompactedPrefixWithStatus(
        existingTranscript: AgentTranscript,
        workingItems: [AgentChatItem],
        earliestChangedIndex: Int? = nil,
        terminalState: AgentSessionRunState? = nil,
        nextSequenceIndex: Int? = nil,
        policy: AgentTranscriptImportPolicy = .canonical,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> (transcript: AgentTranscript, preservedFrozenPrefixTurnCount: Int) {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
            let existingWorkingItemCount = workingSourceItemCountWithoutProjection(from: existingTranscript)
            var usedIncrementalFinalTurnUpdate = false
        #endif
        let existingWorkingTranscript = workingDetailTranscript(from: existingTranscript)
        let rebuiltWorkingTranscript: AgentTranscript
        if let earliestChangedIndex,
           !workingItems.isEmpty,
           let incrementallyUpdatedTranscript = incrementallyUpdatedTranscriptForFinalTurn(
               existingTranscript: existingWorkingTranscript,
               items: workingItems,
               earliestChangedIndex: earliestChangedIndex,
               terminalState: terminalState,
               nextSequenceIndex: nextSequenceIndex,
               policy: policy,
               protection: protection
           )
        {
            #if DEBUG
                usedIncrementalFinalTurnUpdate = true
            #endif
            rebuiltWorkingTranscript = incrementallyUpdatedTranscript
        } else {
            rebuiltWorkingTranscript = buildTranscript(
                from: workingItems,
                terminalState: terminalState,
                nextSequenceIndex: nextSequenceIndex,
                policy: policy,
                compact: false,
                protection: protection,
                quietLocalBaselines: quietLocalBaselines(in: existingWorkingTranscript)
            )
        }
        var mergedTranscript = transcriptByReplacingWorkingTurns(
            in: existingTranscript,
            with: rebuiltWorkingTranscript,
            nextSequenceIndex: nextSequenceIndex ?? rebuiltWorkingTranscript.nextSequenceIndex
        )
        let reusableFrozenPrefixTurnCount = AgentTranscriptDurableFrontierSupport.validatedFrozenPrefixTurnCountForIncrementalReuse(
            in: existingTranscript
        )
        if reusableFrozenPrefixTurnCount != nil {
            mergedTranscript.compactionFrontier = existingTranscript.compactionFrontier
        }
        let requestedCompactionMode: AgentTranscriptCompactionMode = reusableFrozenPrefixTurnCount != nil ? .preserveDurableFrontier : .recomputeAll
        let compactionOutcome = AgentTranscriptCompactor.compactWithOutcome(
            mergedTranscript,
            mode: requestedCompactionMode,
            protection: protection,
            validatedFrozenPrefixTurnCount: (reusableFrozenPrefixTurnCount ?? 0) > 0 ? reusableFrozenPrefixTurnCount : nil
        )
        let compacted = compactionOutcome.transcript
        let preservedFrozenPrefixTurnCount: Int = if let frozenCount = reusableFrozenPrefixTurnCount,
                                                     frozenCount > 0,
                                                     compacted.turns.count >= frozenCount,
                                                     existingTranscript.turns.count >= frozenCount,
                                                     compacted.turns[frozenCount - 1].id == existingTranscript.turns[frozenCount - 1].id
        {
            frozenCount
        } else {
            0
        }
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                let worsening = retentionTierWorseningCounts(from: existingTranscript, to: compacted)
                AgentTranscriptDebugInstrumentation.emitRebuild(.init(
                    existingTurnCount: existingTranscript.turns.count,
                    workingItemsCount: workingItems.count,
                    existingWorkingItemCount: existingWorkingItemCount,
                    appendedRowDelta: workingItems.count - existingWorkingItemCount,
                    usedIncrementalFinalTurnUpdate: usedIncrementalFinalTurnUpdate,
                    reusableFrozenPrefixTurnCount: reusableFrozenPrefixTurnCount,
                    requestedCompactionMode: requestedCompactionMode,
                    tierWorseningCount: worsening.all,
                    legacyNonFullTierWorseningCount: worsening.legacyNonFull,
                    rebuiltTurnCount: compacted.turns.count,
                    durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                ))
            }
        #endif
        return (compacted, preservedFrozenPrefixTurnCount)
    }

    package static func validatedReusableFrozenPrefixTurnCount(in transcript: AgentTranscript) -> Int? {
        AgentTranscriptDurableFrontierSupport.validatedFrozenPrefixTurnCountForIncrementalReuse(in: transcript)
    }

    package struct IncrementalFinalTurnUpdateResult {
        package let transcript: AgentTranscript
        package let preservedAllPrecedingTurns: Bool
    }

    package static func incrementallyUpdatedTranscriptForFinalTurn(
        existingTranscript: AgentTranscript,
        items: [AgentChatItem],
        earliestChangedIndex: Int,
        terminalState: AgentSessionRunState? = nil,
        nextSequenceIndex: Int? = nil,
        policy: AgentTranscriptImportPolicy = .canonical,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> AgentTranscript? {
        incrementallyUpdatedTranscriptForFinalTurnWithStatus(
            existingTranscript: existingTranscript,
            items: items,
            earliestChangedIndex: earliestChangedIndex,
            terminalState: terminalState,
            nextSequenceIndex: nextSequenceIndex,
            policy: policy,
            protection: protection
        )?.transcript
    }

    package static func incrementallyUpdatedTranscriptForFinalTurnWithStatus(
        existingTranscript: AgentTranscript,
        items: [AgentChatItem],
        earliestChangedIndex: Int,
        terminalState: AgentSessionRunState? = nil,
        nextSequenceIndex: Int? = nil,
        policy: AgentTranscriptImportPolicy = .canonical,
        protection: AgentTranscriptProjectionProtection = .none
    ) -> IncrementalFinalTurnUpdateResult? {
        guard !items.isEmpty,
              !existingTranscript.turns.isEmpty,
              let frozenPrefixTurnCount = AgentTranscriptDurableFrontierSupport.validatedFrozenPrefixTurnCountForIncrementalReuse(
                  in: existingTranscript
              ),
              let finalTurnStartIndex = finalTurnStartIndex(in: items),
              earliestChangedIndex >= finalTurnStartIndex
        else {
            return nil
        }
        let suffixItems = Array(items[finalTurnStartIndex...])
        let rebuiltSuffixTranscript = buildTranscript(
            from: suffixItems,
            terminalState: terminalState,
            nextSequenceIndex: nextSequenceIndex,
            policy: policy,
            compact: false,
            protection: protection,
            quietLocalBaselines: existingTranscript.turns.last.map { quietLocalBaselines(in: .init(turns: [$0])) } ?? [:],
            includeSummaries: false
        )
        guard rebuiltSuffixTranscript.turns.count == 1,
              let rebuiltFinalTurn = rebuiltSuffixTranscript.turns.first,
              let existingFinalTurn = existingTranscript.turns.last,
              existingFinalTurn.request?.id == rebuiltFinalTurn.request?.id
        else {
            return nil
        }
        var updatedTranscript = existingTranscript
        updatedTranscript.turns[updatedTranscript.turns.count - 1] = rebuiltFinalTurn
        updatedTranscript.nextSequenceIndex = nextSequenceIndex ?? updatedTranscript.nextSequenceIndex
        // Fast path for pure streaming text appends on the active final turn: when retention tier,
        // completion state, and non-tool activity count are unchanged, working-unit pressure and
        // tool-tail boundaries are identical to the already-compacted transcript.
        if existingFinalTurn.retentionTier == .full,
           rebuiltFinalTurn.retentionTier == .full,
           existingFinalTurn.isCompleted == rebuiltFinalTurn.isCompleted,
           !existingFinalTurn.isCompleted,
           existingFinalTurn.responseSpans.count == rebuiltFinalTurn.responseSpans.count,
           existingFinalTurn.allActivities.count == rebuiltFinalTurn.allActivities.count,
           !existingFinalTurn.allActivities.contains(where: { $0.itemKind == .toolCall || $0.itemKind == .toolResult }),
           !rebuiltFinalTurn.allActivities.contains(where: { $0.itemKind == .toolCall || $0.itemKind == .toolResult })
        {
            return IncrementalFinalTurnUpdateResult(
                transcript: updatedTranscript,
                preservedAllPrecedingTurns: true
            )
        }
        let outcome = AgentTranscriptCompactor.compactWithOutcome(
            updatedTranscript,
            mode: frozenPrefixTurnCount > 0 ? .preserveDurableFrontier : .recomputeAll,
            protection: protection,
            alreadyTrimmedPrecedingTurns: true,
            validatedFrozenPrefixTurnCount: frozenPrefixTurnCount > 0 ? frozenPrefixTurnCount : nil
        )
        return IncrementalFinalTurnUpdateResult(
            transcript: outcome.transcript,
            preservedAllPrecedingTurns: outcome.preservedAllPrecedingTurns
        )
    }

    package static func lastUserInteractionDate(in items: [AgentChatItem]) -> Date? {
        let userInteraction = items.last(where: isUserInteractionItem(_:))
        return userInteraction?.timestamp
    }

    package static func lastUserInteractionDate(in transcript: AgentTranscript) -> Date? {
        for turn in transcript.turns.reversed() {
            if let interactionDate = lastUserInteractionDate(in: turn) {
                return interactionDate
            }
        }
        return nil
    }

    static func isUserInteractionItem(_ item: AgentChatItem) -> Bool {
        if item.kind == .user {
            return true
        }
        guard item.kind == .toolResult,
              RepoPromptToolNameResolver.isRepoPromptAskUserToolName(item.toolName),
              let result = item.toolResultJSON,
              let data = result.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return false
        }
        return json["response"] != nil
            || json["skipped"] as? Bool == true
            || json["timed_out"] as? Bool == true
    }

    static func lastUserInteractionDate(in turn: AgentTranscriptTurn) -> Date? {
        var latest = turn.summary?.lastUserInteractionAt
        if let requestTimestamp = turn.request?.timestamp {
            latest = max(latest ?? requestTimestamp, requestTimestamp)
        }
        for activity in turn.allActivities {
            guard isUserInteractionItem(activity.toItem()) else { continue }
            let timestamp = activity.timestamp
            latest = max(latest ?? timestamp, timestamp)
        }
        return latest
    }

    @discardableResult
    package static func finalizePendingToolCalls(
        in items: inout [AgentChatItem],
        terminalState: AgentSessionRunState,
        includeExplicitRepoPromptToolCalls: Bool,
        maxSequenceIndexExclusive: Int? = nil,
        nonToolBoundary: Int
    ) -> Int {
        guard !items.isEmpty else { return 0 }
        var finalizedCount = 0
        var consecutiveNonToolItems = 0
        for index in items.indices.reversed() {
            if let maxSequenceIndexExclusive,
               items[index].sequenceIndex >= maxSequenceIndexExclusive
            {
                continue
            }
            switch items[index].kind {
            case .toolCall, .toolResult:
                // Completed results are never force-finalized. Pending calls do not need this check.
                if items[index].kind == .toolResult,
                   runningToolResultStatusWord(from: items[index].toolResultJSON) == nil
                {
                    consecutiveNonToolItems = 0
                    continue
                }
                // Preserve the explicit RepoPrompt exclusion for both pending calls and results.
                if let toolName = items[index].toolName,
                   RepoPromptToolNameResolver.isRepoPromptToolNameAfterNormalization(toolName),
                   !includeExplicitRepoPromptToolCalls
                {
                    consecutiveNonToolItems = 0
                    continue
                }
                let fallback = terminalFallbackToolResult(for: terminalState, item: items[index])
                var updated = items[index]
                if updated.kind == .toolCall { updated.kind = .toolResult }
                updated.toolResultJSON = fallback.json
                updated.text = fallback.json
                updated.toolIsError = fallback.isError
                items[index] = updated
                finalizedCount += 1
                consecutiveNonToolItems = 0
            default:
                consecutiveNonToolItems += 1
                if consecutiveNonToolItems >= nonToolBoundary {
                    return finalizedCount
                }
            }
        }
        return finalizedCount
    }

    package static func isAgentControlToolName(_ raw: String?) -> Bool {
        let normalized = RepoPromptToolNameResolver.normalizedRepoPromptToolName(raw ?? "")
        return normalized == "agent_run" || normalized == "agent_explore"
    }

    package static func terminalFallbackToolResult(
        for terminalState: AgentSessionRunState,
        item: AgentChatItem
    ) -> (json: String, isError: Bool) {
        guard isAgentControlToolName(item.toolName) else {
            return (fallbackToolResultJSON(for: terminalState), true)
        }

        let op = agentControlOperation(from: item.toolArgsJSON)
        let status: String
        let reason: String
        let note: String
        let isError: Bool
        switch terminalState {
        case .completed:
            if op == "wait" {
                status = "cancelled"
                reason = "wait_interrupted"
                note = "The agent-run wait was interrupted before a tool result payload was received. If the child run is still active, call agent_run.wait again."
                isError = false
            } else {
                status = "completed"
                reason = "result_missing_after_turn_completed"
                note = "No tool result payload was received before the agent turn completed."
                isError = false
            }
        case .cancelled:
            status = "cancelled"
            reason = op == "wait" ? "wait_interrupted" : "run_cancelled"
            note = "The agent-run control call was interrupted before a tool result payload was received."
            isError = false
        case .failed:
            status = "failed"
            reason = "run_failed"
            note = "No tool result payload was received before the agent run failed."
            isError = true
        default:
            status = "cancelled"
            reason = "run_ended"
            note = "No tool result payload was received before the agent run ended."
            isError = false
        }
        var payload: [String: Any] = [
            "status": status,
            "reason": reason,
            "note": note
        ]
        if let op {
            payload["op"] = op
        }
        if let toolName = item.toolName?.trimmingCharacters(in: .whitespacesAndNewlines), !toolName.isEmpty {
            payload["tool"] = RepoPromptToolNameResolver.normalizedRepoPromptToolName(toolName)
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
           let json = String(data: data, encoding: .utf8)
        {
            return (json, isError)
        }
        return ("{\"status\":\"\(status)\",\"reason\":\"\(reason)\"}", isError)
    }

    static func agentControlOperation(from argsJSON: String?) -> String? {
        guard let raw = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let op = object["op"] as? String
        else {
            return nil
        }
        let trimmed = op.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    static func runningToolResultStatusWord(from raw: String?) -> String? {
        guard let object = AgentToolResultProcessingContext.toolResultObject(from: raw),
              let rawStatus = toolResultString(object: object, key: "status")?
              .trimmingCharacters(in: .whitespacesAndNewlines)
              .lowercased()
        else {
            return nil
        }
        if AgentTranscriptToolStatusSemantics.isBackgroundOracleResult(object) {
            return nil
        }
        switch rawStatus {
        case "running", "in_progress", "pending":
            return rawStatus
        default:
            return nil
        }
    }

    static func toolResultString(object: [String: Any], key: String) -> String? {
        if let string = object[key] as? String {
            return string
        }
        if let number = object[key] as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    static func fallbackToolResultJSON(for terminalState: AgentSessionRunState) -> String {
        let status: String
        let reason: String
        switch terminalState {
        case .cancelled:
            status = "failed"
            reason = "run_cancelled"
        case .failed:
            status = "failed"
            reason = "run_failed"
        case .completed:
            status = "failed"
            reason = "result_missing"
        default:
            status = "failed"
            reason = "run_ended"
        }
        let payload: [String: Any] = [
            "status": status,
            "reason": reason,
            "note": "No tool result payload was received before the run ended."
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return "{\"status\":\"\(status)\",\"reason\":\"\(reason)\"}"
    }

    static func finalTurnStartIndex(in items: [AgentChatItem]) -> Int? {
        items.lastIndex(where: { $0.kind == .user })
    }

    package static func importLegacyItems(
        _ items: [AgentChatItem],
        terminalState: AgentSessionRunState? = nil,
        nextSequenceIndex: Int? = nil,
        quietLocalBaselines: [UUID: AgentTranscriptQuietLocalTurn] = [:],
        includeSummaries: Bool = true
    ) -> AgentTranscript {
        guard !items.isEmpty else {
            return AgentTranscript(version: 3, turns: [], nextSequenceIndex: nextSequenceIndex ?? 0)
        }
        let orderedItems = items.sorted { lhs, rhs in
            if lhs.sequenceIndex == rhs.sequenceIndex {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.sequenceIndex < rhs.sequenceIndex
        }
        var turns: [AgentTranscriptTurn] = []
        var currentTurn: AgentTranscriptTurn?
        var currentSpan: AgentTranscriptProviderResponseSpan?
        // The observed span array is not read until flush. Accumulate locally to avoid
        // copying its growing activity prefix on every observed-property append.
        var currentSpanActivities: [AgentTranscriptActivity] = []
        var pendingStableExecutionIDsByToolName: [String: [String]] = [:]
        let processingContext = AgentToolResultProcessingContext()

        func finalizeSpan(
            _ span: inout AgentTranscriptProviderResponseSpan,
            isCompleted: Bool
        ) {
            if isCompleted {
                span.lifecycle = .completed
                span.completedAt = span.completedAt ?? span.lastActivityAt ?? span.startedAt
            } else {
                span.lifecycle = .open
                span.completedAt = nil
            }
        }

        func flushCurrentTurn(isCompleted: Bool, terminalState: AgentSessionRunState?) {
            guard var turn = currentTurn else { return }
            if var span = currentSpan {
                if !currentSpanActivities.isEmpty {
                    span.activities = currentSpanActivities
                }
                currentSpanActivities = []
                finalizeSpan(&span, isCompleted: isCompleted)
                turn.responseSpans.append(span)
            }
            finalizeTurn(
                &turn,
                priorTurns: turns,
                terminalState: terminalState,
                isCompleted: isCompleted,
                includeSummaries: includeSummaries
            )
            if turn.request != nil || !turn.responseSpans.isEmpty {
                turns.append(turn)
            }
            currentTurn = nil
            currentSpan = nil
            pendingStableExecutionIDsByToolName.removeAll(keepingCapacity: false)
        }

        func ensureCurrentTurn(for item: AgentChatItem) {
            if currentTurn == nil {
                currentTurn = AgentTranscriptTurn(
                    id: item.id,
                    request: nil,
                    startedAt: item.timestamp,
                    lastActivityAt: item.timestamp,
                    completedAt: nil
                )
            }
            if let turnID = currentTurn?.id, currentTurn?.quietLocal == nil,
               let baseline = quietLocalBaselines[turnID], baseline.completedAt != nil
            {
                currentTurn?.quietLocal = baseline
            }
            if currentSpan == nil, let turnID = currentTurn?.id {
                currentSpan = AgentTranscriptProviderResponseSpan(
                    id: deterministicSpanID(turnID: turnID, ordinal: currentTurn?.responseSpans.count ?? 0),
                    startedAt: item.timestamp,
                    lastActivityAt: item.timestamp
                )
            }
        }

        for item in orderedItems {
            if item.kind == .user {
                flushCurrentTurn(isCompleted: true, terminalState: nil)
                currentTurn = AgentTranscriptTurn(
                    id: item.id,
                    request: AgentTranscriptRequestAnchor(from: item),
                    startedAt: item.timestamp,
                    lastActivityAt: nil,
                    completedAt: nil
                )
                currentSpan = AgentTranscriptProviderResponseSpan(
                    id: deterministicSpanID(turnID: item.id, ordinal: 0),
                    startedAt: item.timestamp
                )
                if let baseline = quietLocalBaselines[item.id], baseline.completedAt != nil {
                    currentTurn?.quietLocal = baseline
                }
                continue
            }
            ensureCurrentTurn(for: item)
            guard currentSpan != nil else { continue }
            var toolExecution = AgentTranscriptToolNormalizer.toolExecution(for: item, context: processingContext)
            if var resolvedToolExecution = toolExecution {
                let normalizedToolName = AgentTranscriptToolNormalizer.normalizedToolName(item.toolName) ?? ""
                if item.toolInvocationID == nil, !normalizedToolName.isEmpty {
                    switch item.kind {
                    case .toolCall:
                        pendingStableExecutionIDsByToolName[normalizedToolName, default: []].append(resolvedToolExecution.stableExecutionID)
                    case .toolResult:
                        if var pendingIDs = pendingStableExecutionIDsByToolName[normalizedToolName], let matchedStableID = pendingIDs.popLast() {
                            resolvedToolExecution.stableExecutionID = matchedStableID
                            pendingStableExecutionIDsByToolName[normalizedToolName] = pendingIDs
                        }
                    default:
                        break
                    }
                }
                toolExecution = resolvedToolExecution
            }
            let activity = AgentTranscriptActivity(
                from: item,
                toolExecution: toolExecution,
                role: AgentTranscriptActivity.defaultRole(for: item),
                sealsAssistantBoundary: sealsAssistantBoundary(for: item, toolExecution: toolExecution)
            )
            currentSpanActivities.append(activity)
            currentSpan?.lastActivityAt = item.timestamp
            currentTurn?.lastActivityAt = item.timestamp
        }
        let shouldCloseTrailingTurn = !(terminalState?.isActive ?? false)
        flushCurrentTurn(
            isCompleted: shouldCloseTrailingTurn,
            terminalState: terminalState
        )

        let maxSequence = orderedItems.map(\.sequenceIndex).max() ?? -1
        return AgentTranscript(
            version: 3,
            turns: turns,
            nextSequenceIndex: nextSequenceIndex ?? (maxSequence + 1)
        )
    }

    static func fullRows(for turn: AgentTranscriptTurn) -> [AgentChatItem] {
        var rows = turn.request.map { [$0.toItem()] } ?? []
        rows.append(contentsOf: turn.allActivities.map { $0.toItem() })
        return rows
    }

    package static func flattenFullTranscript(_ transcript: AgentTranscript) -> [AgentChatItem] {
        let rows = transcript.turns.flatMap(fullRows)
        return rows.sorted { lhs, rhs in
            if lhs.sequenceIndex == rhs.sequenceIndex {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.sequenceIndex < rhs.sequenceIndex
        }
    }

    package static func latestAssistantPreviewText(from transcript: AgentTranscript) -> String? {
        for turn in transcript.turns.reversed() {
            if let text = latestAssistantPreviewText(in: turn) {
                return text
            }
        }
        return nil
    }

    /// Extract assistant preview text from a single turn.
    package static func latestAssistantPreviewText(in turn: AgentTranscriptTurn) -> String? {
        if let activity = conclusionActivity(in: turn),
           AgentDisplayableText.hasDisplayableBody(activity.text)
        {
            return activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for activity in turn.allActivities.reversed() where (activity.itemKind == .assistant || activity.itemKind == .assistantInline) && AgentDisplayableText.hasDisplayableBody(activity.text) {
            return activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    /// Assemble the terminal MCP response from the contiguous trailing assistant run.
    ///
    /// This intentionally leaves historical activities and conclusion selection unchanged.
    package static func terminalAssistantResponseText(in turn: AgentTranscriptTurn) -> String? {
        contiguousTrailingAssistantText(
            turn.allActivities.map { (kind: $0.itemKind, text: $0.text) }
        )
    }

    /// Source-item fallback for terminal MCP snapshots whose derived transcript is missing or stale.
    package static func terminalAssistantResponseText(from items: [AgentChatItem]) -> String? {
        let orderedItems = items.sorted { lhs, rhs in
            if lhs.sequenceIndex == rhs.sequenceIndex {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.sequenceIndex < rhs.sequenceIndex
        }
        return contiguousTrailingAssistantText(
            orderedItems.map { (kind: $0.kind, text: $0.text) }
        )
    }

    static func contiguousTrailingAssistantText(
        _ fragments: [(kind: AgentChatItemKind, text: String)]
    ) -> String? {
        var trailingFragments: [String] = []
        for fragment in fragments.reversed() {
            guard fragment.kind == .assistant || fragment.kind == .assistantInline else {
                break
            }
            trailingFragments.append(fragment.text)
        }
        guard !trailingFragments.isEmpty else { return nil }
        let text = trailingFragments.reversed().joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentDisplayableText.hasDisplayableBody(text) ? text : nil
    }

    /// Extract the latest error text from the transcript.
    package static func latestErrorText(from transcript: AgentTranscript, latestTurnOnly: Bool) -> String? {
        let turns = latestTurnOnly ? transcript.turns.suffix(1) : transcript.turns[...]
        for turn in turns.reversed() {
            let liveErrors = turn.allActivities.reversed().filter { $0.itemKind == .error }
                .map { ($0.sequenceIndex, $0.text) }
            let retainedErrors = (turn.summary?.normalizedRecoveryDiagnostics ?? [])
                .filter { $0.itemKind == .error }.map { ($0.sequenceIndex, $0.text) }
            for (_, text) in (liveErrors + retainedErrors).sorted(by: { $0.0 > $1.0 }) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }
}
