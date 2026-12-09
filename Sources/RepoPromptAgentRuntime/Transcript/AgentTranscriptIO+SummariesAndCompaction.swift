import CryptoKit
import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

extension AgentTranscriptIO {
    static func finalizeTurn(
        _ turn: inout AgentTranscriptTurn,
        priorTurns: [AgentTranscriptTurn],
        terminalState: AgentSessionRunState?,
        isCompleted: Bool,
        includeSummaries: Bool = true
    ) {
        let activities = turn.allActivities
        turn.terminalState = terminalState ?? turn.terminalState
        turn.lastActivityAt = turn.lastActivityAt ?? activities.last?.timestamp
        if isCompleted {
            turn.completedAt = turn.completedAt ?? turn.lastActivityAt ?? turn.request?.timestamp ?? turn.startedAt
        } else {
            turn.completedAt = nil
        }
        // The same conclusion-selection pass serves canonical and certified local views.
        // A carrier must already exist unless every certified member is an independently
        // certified host marker. A late marker may land after a new user request; capture
        // that recipient's ordinary state here, never borrow the older wake's baseline.
        var canonicalConclusion = ConclusionInputs()
        var localConclusion = ConclusionInputs()
        var hasLocalInputs = turn.quietLocal != nil
        var hasCertifiedMember = false
        var allCertifiedMembersAreHostMarkers = true
        for activity in activities {
            if let wakeID = activity.quietCheckInWakeID {
                hasCertifiedMember = true
                let isHostMarker = activity.itemKind == .system && wakeID == activity.id
                allCertifiedMembersAreHostMarkers = allCertifiedMembersAreHostMarkers && isHostMarker
                if !hasLocalInputs, isHostMarker {
                    localConclusion = canonicalConclusion
                    hasLocalInputs = true
                }
            } else if hasLocalInputs {
                localConclusion.append(activity)
            }
            canonicalConclusion.append(activity)
        }
        turn.conclusionActivityID = canonicalConclusion.conclusionID
        if !hasCertifiedMember {
            turn.quietLocal = nil
        }
        if hasCertifiedMember, turn.quietLocal != nil || allCertifiedMembersAreHostMarkers {
            turn.quietLocal = AgentTranscriptQuietLocalTurn(
                summary: nil, conclusionActivityID: localConclusion.conclusionID,
                completedAt: localConclusion.lastActivityAt ?? turn.request?.timestamp ?? turn.startedAt
            )
        }
        for index in turn.responseSpans.indices {
            let summaries = buildCollapsedSummaries(for: turn.responseSpans[index], in: turn)
            turn.responseSpans[index].collapsedSummary = summaries.canonical
            if turn.quietLocal != nil {
                turn.responseSpans[index].quietLocal = AgentTranscriptQuietLocalSpan(collapsedSummary: summaries.local)
            }
        }
        if isCompleted, turn.retentionTier == .full {
            let toolCount = AgentTranscriptProjectionBuilder.standaloneToolBlockCount(for: turn)
            // When finalizing the newest turn, it is visited first in reverse order with the full
            // global tail budget and no prior frozen limit, so its allocated limit is independent
            // of earlier turns.
            let allocatedLimit = min(
                toolCount,
                AgentTranscriptProjectionBuilder.globalDetailedToolTailLimit
            )
            turn.frozenDetailedToolTailLimit = AgentTranscriptProjectionBuilder.groupedHistoryWouldCollapse(
                in: turn,
                detailedToolTailLimit: allocatedLimit
            ) ? allocatedLimit : nil
        } else {
            turn.frozenDetailedToolTailLimit = nil
        }
        // Keep both outputs from the already-required passes: this same build may
        // downshift before a full-tier trim has cleared the canonical summary.
        if includeSummaries {
            let summaries = buildSummaries(for: turn)
            turn.summary = summaries.canonical
            turn.quietLocal?.summary = summaries.local
        } else {
            turn.summary = nil
            turn.quietLocal?.summary = nil
        }
    }

    struct ConclusionInputs {
        var lastMiddleSequenceIndex = Int.min
        var lastAssistant: AgentTranscriptActivity?
        var lastSubstantiveAssistant: AgentTranscriptActivity?
        var lastActivityAt: Date?

        var conclusionID: UUID? {
            lastSubstantiveAssistant?.id ?? lastAssistant?.id
        }

        mutating func append(_ activity: AgentTranscriptActivity) {
            lastActivityAt = activity.timestamp
            guard activity.itemKind == .assistant || activity.itemKind == .assistantInline else {
                lastMiddleSequenceIndex = activity.sequenceIndex
                lastAssistant = nil
                lastSubstantiveAssistant = nil
                return
            }
            guard activity.sequenceIndex > lastMiddleSequenceIndex,
                  AgentDisplayableText.hasDisplayableBody(activity.text) else { return }
            lastAssistant = activity
            if activity.isSubstantiveAssistant {
                lastSubstantiveAssistant = activity
            }
        }
    }

    /// Both views share the existing source pass. Only execution metadata and bounded
    /// summary contributions are accumulated, never another retained activity history.
    struct SummaryInputs {
        var activityCount = 0
        var middleCount = 0
        var assistantCount = 0
        var progressCount = 0
        var noteCount = 0
        var hadError = false
        var conclusion: AgentTranscriptActivity?
        var lastUserInteractionAt: Date?
        var lastAssistantText: String?
        var lastThinkingText: String?
        var executionIDs: [String] = []
        var executionByID: [String: AgentTranscriptToolExecution] = [:]
        var recoveryDiagnostics: [AgentTranscriptRecoveryDiagnostic] = []

        var executions: [AgentTranscriptToolExecution] {
            executionIDs.compactMap { executionByID[$0] }
        }

        mutating func append(_ activity: AgentTranscriptActivity, conclusionID: UUID?) {
            activityCount += 1
            if activity.id == conclusionID, conclusion == nil {
                conclusion = activity
            }
            hadError = hadError || activity.itemKind == .error
            if activity.itemKind == .user || activity.itemKind == .toolResult,
               AgentTranscriptIO.isUserInteractionItem(activity.toItem())
            {
                lastUserInteractionAt = max(lastUserInteractionAt ?? activity.timestamp, activity.timestamp)
            }
            if var diagnostic = activity.recoveryDiagnostic {
                diagnostic.align(to: activity.id, timestamp: activity.timestamp, sequenceIndex: activity.sequenceIndex)
                recoveryDiagnostics.append(diagnostic)
            }
            guard !AgentTranscriptToolVisibilityPolicy.shouldSuppressActivity(activity) else { return }
            if activity.itemKind == .toolCall || activity.itemKind == .toolResult, let execution = activity.toolExecution {
                if let existing = executionByID[execution.stableExecutionID] {
                    executionByID[execution.stableExecutionID] = AgentTranscriptToolStatusSemantics.mergePrecedence(existing.status) <= AgentTranscriptToolStatusSemantics.mergePrecedence(execution.status)
                        ? mergedToolExecutionMetadata(execution, with: existing)
                        : mergedToolExecutionMetadata(existing, with: execution)
                } else {
                    executionIDs.append(execution.stableExecutionID)
                    executionByID[execution.stableExecutionID] = execution
                }
            }
            guard activity.id != conclusionID else { return }
            middleCount += 1
            if activity.itemKind == .assistant || activity.itemKind == .assistantInline, AgentDisplayableText.hasDisplayableBody(activity.text) {
                assistantCount += 1
                lastAssistantText = activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if activity.itemKind == .thinking {
                progressCount += 1
                lastThinkingText = activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if activity.itemKind == .system || activity.itemKind == .error {
                noteCount += 1
            }
        }
    }

    static func buildSummaries(for turn: AgentTranscriptTurn) -> (canonical: AgentTranscriptTurnSummary?, local: AgentTranscriptTurnSummary?) {
        let activities = turn.allActivities
        #if DEBUG
            AgentTranscriptDebugInstrumentation.emitSummaryTraversal(.init(phase: "turn-summary", turnID: turn.id, activityCount: activities.count))
        #endif
        var canonical = SummaryInputs()
        var local = SummaryInputs()
        for activity in activities {
            canonical.append(activity, conclusionID: turn.conclusionActivityID)
            if let baseline = turn.quietLocal, activity.quietCheckInWakeID == nil {
                local.append(activity, conclusionID: baseline.conclusionActivityID)
            }
        }
        return (
            turnSummary(canonical, in: turn, previous: turn.summary),
            turn.quietLocal.map { turnSummary(local, in: turn, previous: $0.summary) } ?? nil
        )
    }

    static func buildSummary(for turn: AgentTranscriptTurn) -> AgentTranscriptTurnSummary? {
        buildSummaries(for: turn).canonical
    }

    static func turnSummary(_ inputs: SummaryInputs, in turn: AgentTranscriptTurn, previous: AgentTranscriptTurnSummary?) -> AgentTranscriptTurnSummary? {
        guard turn.request != nil || inputs.activityCount > 0 || turn.quietLocal != nil else { return nil }
        let toolExecutions = inputs.executions
        let notableTools = Array(NSOrderedSet(array: toolExecutions.compactMap { summarizedToolName($0.toolName) })) as? [String] ?? toolExecutions.compactMap { summarizedToolName($0.toolName) }
        let keyPaths = Array(NSOrderedSet(array: toolExecutions.flatMap(\.keyPaths))) as? [String] ?? []
        let hadWarning = toolExecutions.contains { $0.status == .warning }
        let hadError = inputs.hadError || toolExecutions.contains { $0.status == .failed || $0.status == .cancelled }
        let middleSummaryText = middleSummaryText(
            for: turn.request, activityCount: inputs.middleCount, assistantMessageCount: inputs.assistantCount,
            toolCount: toolExecutions.count, notableTools: notableTools, keyPaths: keyPaths, hadWarning: hadWarning, hadError: hadError
        )
        let conclusionText = inputs.conclusion?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let diagnostics = AgentTranscriptRecoveryDiagnostic.normalizedList((previous?.recoveryDiagnostics ?? []) + inputs.recoveryDiagnostics)
        let lastUserInteractionAt = [turn.request?.timestamp, inputs.lastUserInteractionAt].compactMap(\.self).max()
        return AgentTranscriptTurnSummary(
            middleSummaryItemID: deterministicSummaryItemID(for: turn.id), requestText: turn.request?.text,
            conclusionText: conclusionText, compactConclusionText: compactConclusionText(from: conclusionText), middleSummaryText: middleSummaryText,
            toolCount: toolExecutions.count, notableToolNames: Array(notableTools.prefix(6)), keyPaths: Array(keyPaths.prefix(8)),
            compactedActivityCount: inputs.middleCount, hadWarning: hadWarning, hadError: hadError,
            lastUserInteractionAt: lastUserInteractionAt,
            recoveryDiagnostics: diagnostics.isEmpty ? nil : diagnostics
        )
    }

    static func summarizedToolName(_ rawToolName: String?) -> String? {
        guard let rawToolName else { return nil }
        let normalized = AgentTranscriptToolNormalizer.normalizedToolName(rawToolName) ?? ""
        guard !normalized.isEmpty else { return nil }
        return normalized
    }

    static func buildCollapsedSummaries(
        for span: AgentTranscriptProviderResponseSpan, in turn: AgentTranscriptTurn
    ) -> (canonical: AgentTranscriptGroupedHistorySummary?, local: AgentTranscriptGroupedHistorySummary?) {
        #if DEBUG
            AgentTranscriptDebugInstrumentation.emitSummaryTraversal(.init(phase: "span-summary", turnID: turn.id, activityCount: span.activities.count))
        #endif
        var canonical = SummaryInputs()
        var local = SummaryInputs()
        for activity in span.activities {
            // Span tool statistics exclude the conclusion as well, matching the original owner.
            if activity.id != turn.conclusionActivityID {
                canonical.append(activity, conclusionID: turn.conclusionActivityID)
            }
            if let baseline = turn.quietLocal, activity.quietCheckInWakeID == nil, activity.id != baseline.conclusionActivityID {
                local.append(activity, conclusionID: baseline.conclusionActivityID)
            }
        }
        return (collapsedSummary(canonical), turn.quietLocal == nil ? nil : collapsedSummary(local))
    }

    static func buildCollapsedSummary(
        for span: AgentTranscriptProviderResponseSpan, in turn: AgentTranscriptTurn
    ) -> AgentTranscriptGroupedHistorySummary? {
        buildCollapsedSummaries(for: span, in: turn).canonical
    }

    static func collapsedSummary(_ inputs: SummaryInputs) -> AgentTranscriptGroupedHistorySummary? {
        guard inputs.middleCount > 0 else { return nil }
        let summary = AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: inputs.executions.count, hiddenAssistantCount: inputs.assistantCount,
            hiddenProgressCount: inputs.progressCount, hiddenNoteCount: inputs.noteCount,
            toolSummary: collapsedToolSummary(from: inputs)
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

    static func collapsedToolSummary(from inputs: SummaryInputs) -> AgentTranscriptClusterSummary? {
        let toolExecutions = inputs.executions
        guard !toolExecutions.isEmpty else { return nil }
        let narration = inputs.lastAssistantText ?? inputs.lastThinkingText.flatMap { $0.isEmpty ? nil : $0 }
        return AgentTranscriptSummaryTextFormatter.clusterSummary(
            executions: toolExecutions, shortNarration: narration.flatMap(AgentTranscriptSummaryTextFormatter.displayNarration)
        )
    }

    static func middleSummaryText(
        for request: AgentTranscriptRequestAnchor?, activityCount: Int, assistantMessageCount: Int,
        toolCount: Int, notableTools: [String], keyPaths: [String], hadWarning: Bool, hadError: Bool
    ) -> String? {
        guard activityCount > 0 else { return nil }
        var parts: [String] = []
        if toolCount > 0 {
            parts.append("\(toolCount) tool\(toolCount == 1 ? "" : "s") called")
        }
        if assistantMessageCount > 0 {
            parts.append("\(assistantMessageCount) assistant message\(assistantMessageCount == 1 ? "" : "s")")
        }
        if !keyPaths.isEmpty {
            parts.append("\(keyPaths.count) file\(keyPaths.count == 1 ? "" : "s")")
        }
        if !notableTools.isEmpty {
            parts.append(notableTools.prefix(4).joined(separator: ", "))
        }
        if hadError {
            parts.append("error")
        } else if hadWarning {
            parts.append("warning")
        }
        if parts.isEmpty, let requestText = request?.text.trimmingCharacters(in: .whitespacesAndNewlines), !requestText.isEmpty {
            parts.append("Work completed for \(requestText.prefix(80))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }

    static func deterministicSummaryItemID(for turnID: UUID) -> UUID {
        deterministicUUID(seed: turnID.uuidString + ":middle-summary")
    }

    static func deterministicConclusionItemID(for turnID: UUID) -> UUID {
        deterministicUUID(seed: turnID.uuidString + ":compact-conclusion")
    }

    static func deterministicSpanID(turnID: UUID, ordinal: Int) -> UUID {
        deterministicUUID(seed: turnID.uuidString + ":response-span:\(ordinal)")
    }

    static func deterministicUUID(seed: String) -> UUID {
        let digest = SHA256.hash(data: Data(seed.utf8))
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    static func compactConclusionText(from text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let scalars = text.unicodeScalars
        guard let firstScalar = scalars.firstIndex(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            return nil
        }
        var endScalar = scalars.endIndex
        while endScalar > firstScalar {
            let prev = scalars.index(before: endScalar)
            if !CharacterSet.whitespacesAndNewlines.contains(scalars[prev]) {
                break
            }
            endScalar = prev
        }
        let trimmed: Substring = if let start = firstScalar.samePosition(in: text),
                                    let end = endScalar.samePosition(in: text)
        {
            text[start ..< end]
        } else {
            // Whitespace can share a grapheme with a non-whitespace scalar.
            String(scalars[firstScalar ..< endScalar])[...]
        }
        if let limitIndex = trimmed.index(trimmed.startIndex, offsetBy: 220, limitedBy: trimmed.endIndex),
           limitIndex < trimmed.endIndex
        {
            return String(trimmed[..<limitIndex]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return String(trimmed)
    }

    static func conclusionActivity(in turn: AgentTranscriptTurn) -> AgentTranscriptActivity? {
        guard let conclusionActivityID = turn.conclusionActivityID else { return nil }
        return turn.allActivities.first(where: { $0.id == conclusionActivityID })
    }

    static func truncateArgs(_ rawArgs: String?, max limit: Int) -> String {
        guard let rawArgs, !rawArgs.isEmpty else { return "" }
        return rawArgs.count > limit ? String(rawArgs.prefix(limit)) + "…" : rawArgs
    }
}

enum AgentTranscriptDurableFrontierSupport {
    static let supportedVersion = 1

    static func establishedFrontier(for transcript: AgentTranscript) -> AgentTranscriptCompactionFrontier? {
        let frozenPrefix = transcript.turns.prefix { $0.retentionTier != .full }
        guard let lastFrozenTurn = frozenPrefix.last else { return nil }
        return AgentTranscriptCompactionFrontier(
            version: supportedVersion,
            frozenPrefixTurnCount: frozenPrefix.count,
            lastFrozenTurnID: lastFrozenTurn.id
        )
    }

    static func normalizedTranscript(_ transcript: AgentTranscript) -> AgentTranscript {
        var normalized = transcript
        normalized.compactionFrontier = establishedFrontier(for: transcript)
        return normalized
    }

    static func validatedFrozenPrefixTurnCountForIncrementalReuse(in transcript: AgentTranscript) -> Int? {
        guard !transcript.turns.isEmpty else { return nil }
        guard let frontier = transcript.compactionFrontier else {
            return transcript.turns.dropLast().allSatisfy { $0.retentionTier == .full } ? 0 : nil
        }
        let frozenPrefixTurnCount = frontier.frozenPrefixTurnCount
        guard frontier.version == supportedVersion,
              frozenPrefixTurnCount > 0,
              frozenPrefixTurnCount < transcript.turns.count,
              transcript.turns.indices.contains(frozenPrefixTurnCount - 1),
              transcript.turns[frozenPrefixTurnCount - 1].id == frontier.lastFrozenTurnID,
              transcript.turns.prefix(frozenPrefixTurnCount).allSatisfy({ $0.retentionTier != .full }),
              transcript.turns.dropFirst(frozenPrefixTurnCount).dropLast().allSatisfy({ $0.retentionTier == .full })
        else {
            return nil
        }
        return frozenPrefixTurnCount
    }
}

package enum AgentTranscriptCompactionMode: Equatable {
    case recomputeAll
    case preserveDurableFrontier
}

package enum AgentTranscriptCompactor {
    package static let targetWorkingUnitCount = 55
    package static let softMaxWorkingUnitCount = 65
    package static let hardMaxWorkingUnitCount = 70
    /// Storage-retention invariant: preserve full detail for the transcript suffix anchored
    /// at the earliest of the last visible tool executions. This is intentionally separate
    /// from projection's visual detailed-tool budget even though both are currently 8.
    package static let protectedDetailedToolExecutionTailCount = 8

    private struct ProtectedToolTailRegion {
        let protectedTurnIDs: Set<UUID>
    }

    private struct CompactionPressure {
        let workingUnitCount: Int

        var exceedsSoftLimit: Bool {
            workingUnitCount > AgentTranscriptCompactor.softMaxWorkingUnitCount
        }

        var exceedsTargetLimit: Bool {
            workingUnitCount > AgentTranscriptCompactor.targetWorkingUnitCount
        }

        var exceedsHardLimit: Bool {
            workingUnitCount > AgentTranscriptCompactor.hardMaxWorkingUnitCount
        }

        init(transcript: AgentTranscript) {
            workingUnitCount = AgentTranscriptCompactor.estimatedWorkingUnitCount(for: transcript)
        }

        init(workingUnitCount: Int) {
            self.workingUnitCount = workingUnitCount
        }

        func removingWorkingUnits(_ count: Int) -> CompactionPressure {
            CompactionPressure(workingUnitCount: max(0, workingUnitCount - max(0, count)))
        }

        func adjustingWorkingUnits(delta: Int) -> CompactionPressure {
            CompactionPressure(workingUnitCount: max(0, workingUnitCount + delta))
        }
    }

    struct CompactionOutcome {
        let transcript: AgentTranscript
        /// True when compaction neither downshifted/archived nor structurally modified any turn
        /// strictly before the final turn, preserving bit-exact equality on `0 ..< turns.count - 1`.
        let preservedAllPrecedingTurns: Bool
    }

    package static func compact(
        _ transcript: AgentTranscript,
        mode: AgentTranscriptCompactionMode = .recomputeAll,
        protection: AgentTranscriptProjectionProtection = .none,
        enforceActualByteBackstop: Bool = true
    ) -> AgentTranscript {
        compactWithOutcome(
            transcript,
            mode: mode,
            protection: protection,
            enforceActualByteBackstop: enforceActualByteBackstop
        ).transcript
    }

    static func compactWithOutcome(
        _ transcript: AgentTranscript,
        mode: AgentTranscriptCompactionMode = .recomputeAll,
        protection: AgentTranscriptProjectionProtection = .none,
        enforceActualByteBackstop: Bool = true,
        alreadyTrimmedPrecedingTurns: Bool = false,
        validatedFrozenPrefixTurnCount: Int? = nil
    ) -> CompactionOutcome {
        switch mode {
        case .recomputeAll:
            let trimStart = alreadyTrimmedPrecedingTurns ? max(0, transcript.turns.count - 1) : 0
            let result = recomputedCompaction(
                transcript,
                mode: mode,
                protection: protection,
                trimStartIndex: trimStart
            )
            let normalized: AgentTranscript = if alreadyTrimmedPrecedingTurns,
                                                 result.preservedAllPrecedingTurns,
                                                 result.transcript.turns.last?.retentionTier == .full
            {
                result.transcript
            } else {
                AgentTranscriptDurableFrontierSupport.normalizedTranscript(result.transcript)
            }
            return CompactionOutcome(
                transcript: normalized,
                preservedAllPrecedingTurns: result.preservedAllPrecedingTurns
            )
        case .preserveDurableFrontier:
            guard let frozenPrefixTurnCount = validatedFrozenPrefixTurnCount
                ?? AgentTranscriptDurableFrontierSupport.validatedFrozenPrefixTurnCountForIncrementalReuse(in: transcript),
                frozenPrefixTurnCount > 0
            else {
                return compactWithOutcome(
                    transcript,
                    mode: .recomputeAll,
                    protection: protection,
                    enforceActualByteBackstop: enforceActualByteBackstop,
                    alreadyTrimmedPrecedingTurns: alreadyTrimmedPrecedingTurns
                )
            }
            let trimStart = alreadyTrimmedPrecedingTurns
                ? max(frozenPrefixTurnCount, transcript.turns.count - 1)
                : frozenPrefixTurnCount
            let result = recomputedCompaction(
                transcript,
                mode: mode,
                protection: protection,
                trimStartIndex: trimStart,
                preservedFrozenPrefixTurnCount: frozenPrefixTurnCount
            )
            var compacted = result.transcript
            guard compacted.turns.count >= frozenPrefixTurnCount else {
                return CompactionOutcome(
                    transcript: AgentTranscriptDurableFrontierSupport.normalizedTranscript(compacted),
                    preservedAllPrecedingTurns: false
                )
            }
            if !result.preservedFrozenPrefix {
                // This prevention fix does not promote legacy non-full prefix turns back to `.full`.
                // When the protected tool-tail region overlaps an already-frozen prefix, reusing the
                // full frozen prefix is therefore the least destructive no-worsening behavior: it
                // preserves whatever summary/archived/recoverable legacy detail remains, while new
                // full-detail suffix turns are still protected by the recomputed compaction pass.
                compacted.turns.replaceSubrange(0 ..< frozenPrefixTurnCount, with: transcript.turns.prefix(frozenPrefixTurnCount))
            }
            let normalized: AgentTranscript = if result.preservedAllPrecedingTurns,
                                                 compacted.turns.last?.retentionTier == .full
            {
                compacted
            } else {
                AgentTranscriptDurableFrontierSupport.normalizedTranscript(compacted)
            }
            return CompactionOutcome(
                transcript: normalized,
                preservedAllPrecedingTurns: result.preservedAllPrecedingTurns
            )
        }
    }

    private struct RecomputedCompactionResult {
        let transcript: AgentTranscript
        let preservedFrozenPrefix: Bool
        let preservedAllPrecedingTurns: Bool
    }

    private static func recomputedCompaction(
        _ transcript: AgentTranscript,
        mode: AgentTranscriptCompactionMode,
        protection: AgentTranscriptProjectionProtection,
        trimStartIndex: Int = 0,
        preservedFrozenPrefixTurnCount: Int = 0
    ) -> RecomputedCompactionResult {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
            var downshiftIterationCount = 0
            var archiveIterationCount = 0
            var archivedTurnCount = 0
        #endif
        var copy = transcript
        var tailLimits = AgentTranscriptProjectionBuilder.detailedToolTailLimits(for: copy)
        let initialWorkingUnits = copy.turns.reduce(into: 0) { partial, turn in
            guard turn.retentionTier != .archived else { return }
            partial += AgentTranscriptProjectionBuilder.estimatedBlockCount(
                for: turn,
                detailedToolTailLimit: tailLimits[turn.id] ?? 0
            )
        }
        var pressure = CompactionPressure(workingUnitCount: initialWorkingUnits)
        #if DEBUG
            let initialWorkingUnitCount = pressure.workingUnitCount
        #endif
        let protectedTurnID = protection.protectedTurnID
        guard pressure.exceedsSoftLimit else {
            let trimmed = structurallyTrimmedTranscript(copy, startingAt: trimStartIndex)
            #if DEBUG
                if AgentTranscriptDebugInstrumentation.isEnabled {
                    AgentTranscriptDebugInstrumentation.emitCompaction(.init(
                        mode: mode,
                        initialWorkingUnitCount: initialWorkingUnitCount,
                        finalWorkingUnitCount: CompactionPressure(transcript: trimmed).workingUnitCount,
                        softGuardSkippedScan: true,
                        downshiftIterationCount: 0,
                        archiveIterationCount: 0,
                        archivedTurnCount: 0,
                        protectedToolTailTurnCount: 0,
                        durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                    ))
                }
            #endif
            return RecomputedCompactionResult(
                transcript: trimmed,
                preservedFrozenPrefix: true,
                preservedAllPrecedingTurns: trimStartIndex >= max(0, copy.turns.count - 1)
            )
        }
        let protectedToolTailTurnIDs = protectedToolTailRegion(in: copy).protectedTurnIDs
        let activeContinuationProtectedIDs = activeContinuationProtectedTurnIDs(in: copy.turns)
        let lastTurnIndex = copy.turns.count - 1
        var nextDownshiftIndex = 0
        var modifiedFrozenPrefix = false
        while pressure.exceedsTargetLimit {
            if let downshiftedIndex = applyOldestTierDownshiftIfPossible(
                to: &copy,
                startingAt: &nextDownshiftIndex,
                lastTurnIndex: lastTurnIndex,
                protectedTurnID: protectedTurnID,
                activeContinuationProtectedIDs: activeContinuationProtectedIDs,
                protectedToolTailTurnIDs: protectedToolTailTurnIDs,
                tailLimits: &tailLimits,
                pressure: &pressure
            ) {
                if downshiftedIndex < preservedFrozenPrefixTurnCount {
                    modifiedFrozenPrefix = true
                }
                #if DEBUG
                    downshiftIterationCount += 1
                #endif
                continue
            }
            guard pressure.exceedsHardLimit else {
                break
            }
            let archivedThisPass = archiveOldestEligibleSummariesIfNeeded(
                in: &copy,
                pressure: &pressure,
                protectedTurnID: protectedTurnID,
                protectedToolTailTurnIDs: protectedToolTailTurnIDs,
                modifiedFrozenPrefix: &modifiedFrozenPrefix,
                preservedFrozenPrefixTurnCount: preservedFrozenPrefixTurnCount
            )
            guard archivedThisPass > 0 else {
                break
            }
            #if DEBUG
                archiveIterationCount += 1
                archivedTurnCount += archivedThisPass
            #endif
        }
        let effectiveTrimStart = modifiedFrozenPrefix ? 0 : preservedFrozenPrefixTurnCount
        let trimmed = structurallyTrimmedTranscript(copy, startingAt: effectiveTrimStart)
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                AgentTranscriptDebugInstrumentation.emitCompaction(.init(
                    mode: mode,
                    initialWorkingUnitCount: initialWorkingUnitCount,
                    finalWorkingUnitCount: CompactionPressure(transcript: trimmed).workingUnitCount,
                    softGuardSkippedScan: false,
                    downshiftIterationCount: downshiftIterationCount,
                    archiveIterationCount: archiveIterationCount,
                    archivedTurnCount: archivedTurnCount,
                    protectedToolTailTurnCount: protectedToolTailTurnIDs.count,
                    durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                ))
            }
        #endif
        return RecomputedCompactionResult(
            transcript: trimmed,
            preservedFrozenPrefix: !modifiedFrozenPrefix,
            preservedAllPrecedingTurns: false
        )
    }

    package static func estimatedWorkingUnitCount(for transcript: AgentTranscript) -> Int {
        AgentTranscriptProjectionBuilder.estimatedWorkingUnitCount(for: transcript)
    }

    private static func applyOldestTierDownshiftIfPossible(
        to transcript: inout AgentTranscript,
        startingAt nextDownshiftIndex: inout Int,
        lastTurnIndex: Int,
        protectedTurnID: UUID?,
        activeContinuationProtectedIDs: Set<UUID>,
        protectedToolTailTurnIDs: Set<UUID>,
        tailLimits: inout [UUID: Int],
        pressure: inout CompactionPressure
    ) -> Int? {
        while nextDownshiftIndex < lastTurnIndex {
            let turn = transcript.turns[nextDownshiftIndex]
            let eligible = turn.isCompleted
                && (turn.retentionTier == .full || turn.retentionTier == .condensed)
                && turn.id != protectedTurnID
                && !activeContinuationProtectedIDs.contains(turn.id)
                && !protectedToolTailTurnIDs.contains(turn.id)
            if !eligible {
                nextDownshiftIndex += 1
                continue
            }
            let index = nextDownshiftIndex
            let tailLimit = tailLimits[turn.id] ?? 0
            let oldUnits = tailLimit == 0
                ? AgentTranscriptProjectionBuilder.estimatedBlockCount(for: turn, detailedToolTailLimit: 0)
                : 0
            switch transcript.turns[index].retentionTier {
            case .full:
                transcript.turns[index].retentionTier = .condensed
            case .condensed:
                transcript.turns[index].retentionTier = .summary
                nextDownshiftIndex += 1
            case .summary, .archived:
                nextDownshiftIndex += 1
                continue
            }
            if tailLimit == 0 {
                let newUnits = AgentTranscriptProjectionBuilder.estimatedBlockCount(
                    for: transcript.turns[index],
                    detailedToolTailLimit: 0
                )
                pressure = pressure.adjustingWorkingUnits(delta: newUnits - oldUnits)
            } else {
                tailLimits = AgentTranscriptProjectionBuilder.detailedToolTailLimits(for: transcript)
                pressure = CompactionPressure(transcript: transcript)
            }
            return index
        }
        return nil
    }

    private static func archiveOldestEligibleSummariesIfNeeded(
        in transcript: inout AgentTranscript,
        pressure: inout CompactionPressure,
        protectedTurnID: UUID?,
        protectedToolTailTurnIDs: Set<UUID>,
        modifiedFrozenPrefix: inout Bool,
        preservedFrozenPrefixTurnCount: Int
    ) -> Int {
        guard pressure.exceedsHardLimit, !transcript.turns.isEmpty else { return 0 }
        let lastTurnIndex = transcript.turns.count - 1
        var indicesToArchive: [Int] = []
        var releasedWorkingUnits = 0

        for index in transcript.turns.indices {
            let turn = transcript.turns[index]
            guard isArchivableSummaryTurn(
                turn,
                at: index,
                lastTurnIndex: lastTurnIndex,
                protectedTurnID: protectedTurnID,
                protectedToolTailTurnIDs: protectedToolTailTurnIDs
            ) else {
                continue
            }
            indicesToArchive.append(index)
            releasedWorkingUnits += AgentTranscriptProjectionBuilder.estimatedSummaryWorkingUnitContribution(for: turn)
            if pressure.workingUnitCount - releasedWorkingUnits <= hardMaxWorkingUnitCount {
                break
            }
        }

        guard !indicesToArchive.isEmpty else { return 0 }
        for index in indicesToArchive {
            if index < preservedFrozenPrefixTurnCount {
                modifiedFrozenPrefix = true
            }
            transcript.turns[index].retentionTier = .archived
        }
        pressure = pressure.removingWorkingUnits(releasedWorkingUnits)
        return indicesToArchive.count
    }

    package static func retainedFullDetailBytes(for transcript: AgentTranscript) -> Int {
        transcript.turns.reduce(into: 0) { partial, turn in
            guard turn.retentionTier == .full else { return }
            partial += retainedDetailBytes(for: turn)
        }
    }

    private static func retainedDetailBytes(for turn: AgentTranscriptTurn) -> Int {
        turn.allActivities.reduce(into: 0) { partial, activity in
            partial += activity.text.lengthOfBytes(using: .utf8)
            partial += (activity.reasoning ?? "").lengthOfBytes(using: .utf8)
            guard let execution = activity.toolExecution else { return }
            partial += (execution.argsJSON ?? "").lengthOfBytes(using: .utf8)
            let resultJSON = execution.resultJSON ?? ""
            let resultBytes = resultJSON.lengthOfBytes(using: .utf8)
            if resultJSON != activity.text {
                partial += resultBytes
            }
            partial += (execution.summaryText ?? "").lengthOfBytes(using: .utf8)
        }
    }

    /// Returns the index of the oldest turn eligible for tier downshifting.
    /// The newest turn is always excluded — its inline activities must survive compaction.
    /// While the newest turn is active/pending, keep the latest full-detail continuation suffix
    /// intact so a restored response turn and subsequent steering/user rows do not collapse
    /// before the agent has a chance to answer.
    private static func oldestTierDownshiftableTurnIndex(
        in turns: [AgentTranscriptTurn],
        protectedTurnID: UUID?,
        protectedToolTailTurnIDs: Set<UUID>
    ) -> Int? {
        let lastTurnIndex = turns.count - 1
        let activeContinuationProtectedTurnIDs = activeContinuationProtectedTurnIDs(in: turns)
        return turns.enumerated().first(where: { index, turn in
            index != lastTurnIndex
                && turn.isCompleted
                && (turn.retentionTier == .full || turn.retentionTier == .condensed)
                && turn.id != protectedTurnID
                && !activeContinuationProtectedTurnIDs.contains(turn.id)
                && !protectedToolTailTurnIDs.contains(turn.id)
        })?.offset
    }

    private static func activeContinuationProtectedTurnIDs(in turns: [AgentTranscriptTurn]) -> Set<UUID> {
        guard turns.count >= 2 else { return [] }
        let newestIndex = turns.count - 1
        let newest = turns[newestIndex]
        guard shouldProtectActiveContinuationSuffix(for: newest) else { return [] }

        let precedingRange = turns.indices[..<newestIndex]
        let preferredAnchorIndex = precedingRange.reversed().first { index in
            let turn = turns[index]
            return turn.retentionTier == .full
                && turn.isCompleted
                && turn.hasStoredActivities
        }
        let fallbackAnchorIndex = preferredAnchorIndex ?? precedingRange.reversed().first { index in
            let turn = turns[index]
            return turn.retentionTier == .full
                && turn.isCompleted
        }
        guard let anchorIndex = fallbackAnchorIndex else { return [] }

        return Set(turns[anchorIndex ..< newestIndex].compactMap { turn in
            turn.retentionTier == .full ? turn.id : nil
        })
    }

    private static func shouldProtectActiveContinuationSuffix(for newest: AgentTranscriptTurn) -> Bool {
        guard newest.completedAt == nil else {
            return false
        }
        if let terminalState = newest.terminalState {
            return terminalState.isActive
        }
        if newest.responseSpans.contains(where: { $0.lifecycle == .open }) {
            return true
        }
        if newest.request != nil, newest.responseSpans.isEmpty {
            return true
        }
        return !newest.isCompleted
    }

    private static func isArchivableSummaryTurn(
        _ turn: AgentTranscriptTurn,
        at index: Int,
        lastTurnIndex: Int,
        protectedTurnID: UUID?,
        protectedToolTailTurnIDs: Set<UUID>
    ) -> Bool {
        index != lastTurnIndex
            && turn.isCompleted
            && turn.retentionTier == .summary
            && turn.id != protectedTurnID
            && !protectedToolTailTurnIDs.contains(turn.id)
    }

    private static func protectedToolTailRegion(
        in transcript: AgentTranscript,
        limit: Int = protectedDetailedToolExecutionTailCount
    ) -> ProtectedToolTailRegion {
        #if DEBUG
            let startedAt = Date.timeIntervalSinceReferenceDate
            var turnsVisited = 0
            var spansInspected = 0
            var activitiesInspected = 0
            var alreadyOrderedSpanCount = 0
            var sortedSpanCount = 0
            var summarizedToolSignalUseCount = 0
            var summarizedToolSignalCount = 0

            func emit(countedToolExecutionCount: Int, protectedTurnCount: Int) {
                guard AgentTranscriptDebugInstrumentation.isEnabled else { return }
                AgentTranscriptDebugInstrumentation.emitProtectedTailScan(.init(
                    transcriptTurnCount: transcript.turns.count,
                    limit: limit,
                    turnsVisited: turnsVisited,
                    spansInspected: spansInspected,
                    activitiesInspected: activitiesInspected,
                    alreadyOrderedSpanCount: alreadyOrderedSpanCount,
                    sortedSpanCount: sortedSpanCount,
                    summarizedToolSignalUseCount: summarizedToolSignalUseCount,
                    summarizedToolSignalCount: summarizedToolSignalCount,
                    countedToolExecutionCount: countedToolExecutionCount,
                    protectedTurnCount: protectedTurnCount,
                    durationMS: AgentTranscriptDebugInstrumentation.durationMS(since: startedAt)
                ))
            }
        #endif
        guard limit > 0, !transcript.turns.isEmpty else {
            #if DEBUG
                emit(countedToolExecutionCount: 0, protectedTurnCount: 0)
            #endif
            return ProtectedToolTailRegion(protectedTurnIDs: [])
        }

        var countedToolExecutionCount = 0
        var earliestProtectedTurnIndex: Int?

        for turnIndex in transcript.turns.indices.reversed() {
            #if DEBUG
                turnsVisited += 1
            #endif
            let turn = transcript.turns[turnIndex]
            let remaining = limit - countedToolExecutionCount
            guard remaining > 0 else { break }

            #if DEBUG
                let visibleToolSignalCount = AgentTranscriptDebugInstrumentation.isEnabled
                    ? debugVisibleToolSignalCount(
                        in: turn,
                        limit: remaining,
                        spansInspected: &spansInspected,
                        activitiesInspected: &activitiesInspected,
                        alreadyOrderedSpanCount: &alreadyOrderedSpanCount,
                        sortedSpanCount: &sortedSpanCount
                    )
                    : Self.visibleToolSignalCount(in: turn, limit: remaining)
            #else
                let visibleToolSignalCount = Self.visibleToolSignalCount(in: turn, limit: remaining)
            #endif
            if visibleToolSignalCount > 0 {
                countedToolExecutionCount += visibleToolSignalCount
                earliestProtectedTurnIndex = turnIndex
            } else {
                let summaryToolSignalCount = Self.summarizedToolSignalCount(in: turn)
                if summaryToolSignalCount > 0 {
                    #if DEBUG
                        summarizedToolSignalUseCount += 1
                        summarizedToolSignalCount += min(summaryToolSignalCount, remaining)
                    #endif
                    countedToolExecutionCount += min(summaryToolSignalCount, remaining)
                    earliestProtectedTurnIndex = turnIndex
                }
            }

            if countedToolExecutionCount >= limit {
                break
            }
        }

        guard let earliestProtectedTurnIndex else {
            #if DEBUG
                emit(countedToolExecutionCount: countedToolExecutionCount, protectedTurnCount: 0)
            #endif
            return ProtectedToolTailRegion(protectedTurnIDs: [])
        }

        let protectedTurnIDs = Set(transcript.turns[earliestProtectedTurnIndex...].map(\.id))
        #if DEBUG
            emit(countedToolExecutionCount: countedToolExecutionCount, protectedTurnCount: protectedTurnIDs.count)
        #endif
        return ProtectedToolTailRegion(protectedTurnIDs: protectedTurnIDs)
    }

    #if DEBUG
        private static func debugVisibleToolSignalCount(
            in turn: AgentTranscriptTurn,
            limit: Int,
            spansInspected: inout Int,
            activitiesInspected: inout Int,
            alreadyOrderedSpanCount: inout Int,
            sortedSpanCount: inout Int
        ) -> Int {
            visibleToolSignalCount(in: turn, limit: limit, orderedActivities: { span in
                spansInspected += 1
                if activitiesAreInTranscriptOrder(span.activities) {
                    alreadyOrderedSpanCount += 1
                    return span.activities
                }
                sortedSpanCount += 1
                return span.activities.sorted(by: transcriptActivityPrecedes)
            }, inspectActivity: { activitiesInspected += 1 })
        }
    #endif

    private static func visibleToolSignalCount(
        in turn: AgentTranscriptTurn,
        limit: Int,
        orderedActivities: (AgentTranscriptProviderResponseSpan) -> [AgentTranscriptActivity] = transcriptOrderedActivities,
        inspectActivity: () -> Void = {}
    ) -> Int {
        guard limit > 0 else { return 0 }
        var countedToolExecutionCount = 0
        var seenExecutionIDs: Set<String> = []
        for span in turn.responseSpans {
            for activity in orderedActivities(span) {
                inspectActivity()
                guard activity.itemKind == .toolCall || activity.itemKind == .toolResult else { continue }
                guard !AgentTranscriptToolVisibilityPolicy.shouldSuppressActivity(activity) else { continue }
                let stableExecutionID = activity.toolExecution?.stableExecutionID ?? activity.id.uuidString
                guard seenExecutionIDs.insert(stableExecutionID).inserted else { continue }
                countedToolExecutionCount += 1
                if countedToolExecutionCount >= limit {
                    return countedToolExecutionCount
                }
            }
        }
        return countedToolExecutionCount
    }

    private static func transcriptOrderedActivities(in span: AgentTranscriptProviderResponseSpan) -> [AgentTranscriptActivity] {
        guard !activitiesAreInTranscriptOrder(span.activities) else {
            return span.activities
        }
        return span.activities.sorted(by: transcriptActivityPrecedes)
    }

    private static func activitiesAreInTranscriptOrder(_ activities: [AgentTranscriptActivity]) -> Bool {
        guard activities.count > 1 else { return true }
        for index in activities.indices.dropFirst() {
            let previousIndex = activities.index(before: index)
            if transcriptActivityPrecedes(activities[index], activities[previousIndex]) {
                return false
            }
        }
        return true
    }

    private static func transcriptActivityPrecedes(_ lhs: AgentTranscriptActivity, _ rhs: AgentTranscriptActivity) -> Bool {
        if lhs.sequenceIndex == rhs.sequenceIndex {
            return lhs.timestamp < rhs.timestamp
        }
        return lhs.sequenceIndex < rhs.sequenceIndex
    }

    private static func summarizedToolSignalCount(in turn: AgentTranscriptTurn) -> Int {
        let summaryToolCount = turn.summary?.toolCount ?? 0
        let collapsedToolCount = turn.responseSpans.reduce(0) { partial, span in
            partial + (span.collapsedSummary?.hiddenToolCardCount ?? 0)
        }
        return max(summaryToolCount, collapsedToolCount)
    }

    private static func structurallyTrimmedTranscript(
        _ transcript: AgentTranscript,
        startingAt startIndex: Int = 0
    ) -> AgentTranscript {
        var copy = transcript
        let clampedStart = min(max(0, startIndex), copy.turns.count)
        for index in clampedStart ..< copy.turns.count {
            trimTurnForRetention(&copy.turns[index])
        }
        return copy
    }

    private static func trimTurnForRetention(_ turn: inout AgentTranscriptTurn) {
        switch turn.retentionTier {
        case .full:
            turn.quietLocal?.summary = nil
            turn.summary = nil
            for index in turn.responseSpans.indices {
                turn.responseSpans[index].collapsedSummary = nil
                turn.responseSpans[index].quietLocal = nil
            }
        case .condensed, .summary, .archived:
            let snapshot = turn
            // Capture both views in the owner's already-required summary passes, before
            // the existing destructive trim. Never merge a lossy prefix into new work.
            if turn.summary == nil {
                let summaries = AgentTranscriptIO.buildSummaries(for: snapshot)
                turn.summary = summaries.canonical
                turn.quietLocal?.summary = summaries.local
            }
            for index in turn.responseSpans.indices {
                trimSpanForRetention(&turn.responseSpans[index], in: snapshot, tier: turn.retentionTier)
            }
            if let summary = turn.summary {
                turn.summary = normalizeSummaryForRetention(summary, tier: turn.retentionTier)
            }
            if let summary = turn.quietLocal?.summary {
                turn.quietLocal?.summary = normalizeSummaryForRetention(summary, tier: turn.retentionTier)
            }
            if turn.retentionTier == .archived {
                for index in turn.responseSpans.indices {
                    turn.responseSpans[index].quietLocal = nil
                }
            }
        }
    }

    private static func trimSpanForRetention(
        _ span: inout AgentTranscriptProviderResponseSpan,
        in turn: AgentTranscriptTurn,
        tier: AgentTranscriptRetentionTier
    ) {
        if span.lastActivityAt == nil {
            span.lastActivityAt = span.activities.last?.timestamp
        }
        if span.completedAt == nil, span.lifecycle != .open {
            span.completedAt = span.lastActivityAt ?? span.startedAt
        }
        if turn.summary == nil, turn.quietLocal != nil, span.quietLocal == nil, tier != .full {
            let summaries = AgentTranscriptIO.buildCollapsedSummaries(for: span, in: turn)
            span.collapsedSummary = span.collapsedSummary ?? summaries.canonical
            span.quietLocal = AgentTranscriptQuietLocalSpan(collapsedSummary: summaries.local)
        }
        switch tier {
        case .full:
            span.collapsedSummary = nil
            if !turn.isCompleted || span.lifecycle == .open {
                span.fullRenderGroupedHistoryCache = nil
            }
        case .condensed, .summary:
            span.fullRenderGroupedHistoryCache = nil
            if span.collapsedSummary == nil {
                span.collapsedSummary = AgentTranscriptIO.buildCollapsedSummary(for: span, in: turn)
            }
            let conclusionID = turn.conclusionActivityID
            span.activities = span.activities.filter { $0.id == conclusionID }
        case .archived:
            span.fullRenderGroupedHistoryCache = nil
            span.collapsedSummary = nil
            let conclusionID = turn.conclusionActivityID
            span.activities = span.activities.filter { $0.id == conclusionID }
        }
    }

    private static func normalizeSummaryForRetention(
        _ summary: AgentTranscriptTurnSummary,
        tier: AgentTranscriptRetentionTier
    ) -> AgentTranscriptTurnSummary {
        var normalized = summary
        normalized.requestText = nil
        if normalized.compactConclusionText == nil {
            normalized.compactConclusionText = AgentTranscriptIO.compactConclusionText(from: normalized.conclusionText)
        }
        switch tier {
        case .full:
            break
        case .condensed:
            break
        case .summary, .archived:
            normalized.conclusionText = nil
        }
        return normalized
    }
}

package struct AgentTranscriptTurnProjectionCache: Equatable {
    package struct ValidationToken: Equatable {
        package let turnID: UUID
        // Retained paths and request metadata can change after the turn has completed.
        package let request: AgentTranscriptRequestAnchor?
        package let retentionTier: AgentTranscriptRetentionTier
        package let isCompleted: Bool
        package let responseSpanCount: Int
        package let activityCount: Int
        package let conclusionActivityID: UUID?
        package let frozenDetailedToolTailLimit: Int?
        package var quietLocal: AgentTranscriptQuietLocalTurn?
        package var excludingQuiet: Bool = false
        package var replyPresentation: Bool = false
        package var activityRevisions: [UUID] = []
        package var effectiveTailLimit: Int?
        package var presentationSummary: AgentTranscriptTurnSummary?
        package var presentationCompletedAt: Date?
        package var presentationLastActivityAt: Date?
        package var presentationStartedAt: Date?
        package var presentationSpanSummaries: [AgentTranscriptGroupedHistorySummary?] = []

        package init(
            turnID: UUID,
            request: AgentTranscriptRequestAnchor?,
            retentionTier: AgentTranscriptRetentionTier,
            isCompleted: Bool,
            responseSpanCount: Int,
            activityCount: Int,
            conclusionActivityID: UUID?,
            frozenDetailedToolTailLimit: Int?,
            quietLocal: AgentTranscriptQuietLocalTurn? = nil,
            excludingQuiet: Bool = false,
            replyPresentation: Bool = false,
            activityRevisions: [UUID] = [],
            effectiveTailLimit: Int? = nil,
            presentationSummary: AgentTranscriptTurnSummary? = nil,
            presentationCompletedAt: Date? = nil,
            presentationLastActivityAt: Date? = nil,
            presentationStartedAt: Date? = nil,
            presentationSpanSummaries: [AgentTranscriptGroupedHistorySummary?] = []
        ) {
            self.turnID = turnID
            self.request = request
            self.retentionTier = retentionTier
            self.isCompleted = isCompleted
            self.responseSpanCount = responseSpanCount
            self.activityCount = activityCount
            self.conclusionActivityID = conclusionActivityID
            self.frozenDetailedToolTailLimit = frozenDetailedToolTailLimit
            self.quietLocal = quietLocal
            self.excludingQuiet = excludingQuiet
            self.replyPresentation = replyPresentation
            self.activityRevisions = activityRevisions
            self.effectiveTailLimit = effectiveTailLimit
            self.presentationSummary = presentationSummary
            self.presentationCompletedAt = presentationCompletedAt
            self.presentationLastActivityAt = presentationLastActivityAt
            self.presentationStartedAt = presentationStartedAt
            self.presentationSpanSummaries = presentationSpanSummaries
        }
    }

    package let token: ValidationToken
    package let workingBlocks: [AgentTranscriptRenderBlock]
    package let archivedBlocks: [AgentTranscriptRenderBlock]
    package let workingRows: [AgentChatItem]
    package let archivedRows: [AgentChatItem]
    package let rowAnchorIndex: [UUID: AgentTranscriptAnchor]

    package init(
        token: ValidationToken,
        workingBlocks: [AgentTranscriptRenderBlock],
        archivedBlocks: [AgentTranscriptRenderBlock],
        workingRows: [AgentChatItem],
        archivedRows: [AgentChatItem],
        rowAnchorIndex: [UUID: AgentTranscriptAnchor],
        anchorBlockIndex: [AgentTranscriptAnchor: String]
    ) {
        self.token = token
        self.workingBlocks = workingBlocks
        self.archivedBlocks = archivedBlocks
        self.workingRows = workingRows
        self.archivedRows = archivedRows
        self.rowAnchorIndex = rowAnchorIndex
        self.anchorBlockIndex = anchorBlockIndex
    }

    package let anchorBlockIndex: [AgentTranscriptAnchor: String]
}

package struct AgentTranscriptProjectionBuildResult: Equatable {
    package let projection: AgentTranscriptProjection
    package let updatedTurnCaches: [UUID: AgentTranscriptTurnProjectionCache]

    package init(
        projection: AgentTranscriptProjection,
        updatedTurnCaches: [UUID: AgentTranscriptTurnProjectionCache]
    ) {
        self.projection = projection
        self.updatedTurnCaches = updatedTurnCaches
    }
}
