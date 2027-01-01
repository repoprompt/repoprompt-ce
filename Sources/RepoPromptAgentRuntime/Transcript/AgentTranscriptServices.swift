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
        includeSummaries: Bool = true
    ) -> AgentTranscript {
        let transcript = importLegacyItems(
            filteredLegacyItems(items, policy: policy),
            terminalState: terminalState,
            nextSequenceIndex: nextSequenceIndex,
            includeSummaries: includeSummaries
        )
        return compact ? AgentTranscriptCompactor.compact(transcript, protection: protection) : transcript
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
        AgentTranscriptPolicyPipeline.persistedTranscriptOnly(
            from: transcript,
            protection: protection
        )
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
        var rebuiltWorkingTranscript: AgentTranscript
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
                protection: protection
            )
            restoreSettledOutcomes(from: existingWorkingTranscript, in: &rebuiltWorkingTranscript)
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

    /// Import closes earlier turns without a run outcome. Match by request identity,
    /// never by position, since retention can change the prefix.
    private static func restoreSettledOutcomes(from existing: AgentTranscript, in rebuilt: inout AgentTranscript) {
        let prior = Dictionary(existing.turns.indices.map { (existing.turns[$0].id, $0) }, uniquingKeysWith: { _, newest in newest })
        let last = rebuilt.turns.indices.last
        for index in rebuilt.turns.indices {
            guard let oldIndex = prior[rebuilt.turns[index].id] else { continue }
            let old = existing.turns[oldIndex]
            if index != last, let state = old.terminalState, !state.isActive, state != .idle {
                rebuilt.turns[index].terminalState = state
            }
            if index == last {
                preserveRequestReply(from: old, in: &rebuilt.turns[index])
            } else {
                rebuilt.turns[index].recordedRequestReply = old.recordedRequestReply
            }
        }
    }

    /// A compact or periodic wake can finish, fail, or even add another assistant
    /// message without a new request. Keep the live lifecycle for that run. A user
    /// row with only host notices may still be waiting for startup.
    private static func preserveRequestReply(from previous: AgentTranscriptTurn, in turn: inout AgentTranscriptTurn) {
        guard let request = turn.request, request.id == previous.request?.id else { return }
        if let recorded = previous.recordedRequestReply {
            turn.recordedRequestReply = recorded
        } else if let reply = previous.settledRequestReply, turn.settledRequestReply != reply,
                  previous.responseSpans.contains(where: { span in span.activities.contains { $0.itemKind != .system } })
        {
            turn.recordedRequestReply = reply
        }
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
            includeSummaries: false
        )
        guard rebuiltSuffixTranscript.turns.count == 1,
              var rebuiltFinalTurn = rebuiltSuffixTranscript.turns.first,
              let existingFinalTurn = existingTranscript.turns.last,
              existingFinalTurn.request?.id == rebuiltFinalTurn.request?.id
        else {
            return nil
        }
        preserveRequestReply(from: existingFinalTurn, in: &rebuiltFinalTurn)
        var updatedTranscript = existingTranscript
        updatedTranscript.turns[updatedTranscript.turns.count - 1] = rebuiltFinalTurn
        updatedTranscript.nextSequenceIndex = nextSequenceIndex ?? updatedTranscript.nextSequenceIndex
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
        guard let raw, containsRunningToolStatusCandidate(raw),
              let object = AgentToolResultProcessingContext.toolResultObject(from: raw),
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

    private static func containsRunningToolStatusCandidate(_ raw: String) -> Bool {
        let utf8 = raw.utf8
        if utf8.count < 16 {
            return false
        }
        if containsUTF8Literal(utf8, "\\u") {
            return true
        }
        guard containsUTF8Literal(utf8, "\"status\"") else {
            return false
        }
        return containsASCIIFoldedUTF8Literal(utf8, "running")
            || containsASCIIFoldedUTF8Literal(utf8, "in_progress")
            || containsASCIIFoldedUTF8Literal(utf8, "pending")
    }

    private static func containsUTF8Literal(_ haystack: String.UTF8View, _ needle: StaticString) -> Bool {
        let needleCount = needle.utf8CodeUnitCount
        guard needleCount > 0, haystack.count >= needleCount else { return false }
        return needle.withUTF8Buffer { needleBytes in
            let first = needleBytes[0]
            var index = haystack.startIndex
            let lastStartOffset = haystack.count - needleCount
            var offset = 0
            while offset <= lastStartOffset {
                if haystack[index] == first {
                    var h = haystack.index(after: index)
                    var matched = true
                    var n = 1
                    while n < needleCount {
                        if haystack[h] != needleBytes[n] {
                            matched = false
                            break
                        }
                        h = haystack.index(after: h)
                        n += 1
                    }
                    if matched { return true }
                }
                index = haystack.index(after: index)
                offset += 1
            }
            return false
        }
    }

    private static func containsASCIIFoldedUTF8Literal(_ haystack: String.UTF8View, _ loweredNeedle: StaticString) -> Bool {
        let needleCount = loweredNeedle.utf8CodeUnitCount
        guard needleCount > 0, haystack.count >= needleCount else { return false }
        return loweredNeedle.withUTF8Buffer { needleBytes in
            let first = needleBytes[0]
            var index = haystack.startIndex
            let lastStartOffset = haystack.count - needleCount
            var offset = 0
            while offset <= lastStartOffset {
                let rawByte = haystack[index]
                let folded = (rawByte >= 65 && rawByte <= 90) ? (rawByte + 32) : rawByte
                if folded == first {
                    var h = haystack.index(after: index)
                    var matched = true
                    var n = 1
                    while n < needleCount {
                        let b = haystack[h]
                        let fb = (b >= 65 && b <= 90) ? (b + 32) : b
                        if fb != needleBytes[n] {
                            matched = false
                            break
                        }
                        h = haystack.index(after: h)
                        n += 1
                    }
                    if matched { return true }
                }
                index = haystack.index(after: index)
                offset += 1
            }
            return false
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
