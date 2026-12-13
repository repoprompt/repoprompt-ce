import CryptoKit
import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

extension AgentTranscriptIO {
    private struct ConversationReplayWriter {
        private(set) var text = ""
        private(set) var utf8ByteCount = 0
        var hasLine = false

        mutating func appendLine(_ line: String) {
            if hasLine {
                text.append("\n")
                utf8ByteCount += 1
            }
            text.append(line)
            utf8ByteCount += line.utf8.count
            hasLine = true
        }
    }

    enum BoundedReplayOmissionPriority: Int {
        case conclusionAssistant = 1
        case context = 2
        case intermediateAssistant = 3
        case toolCall = 4
        case toolResult = 5
    }

    struct BoundedReplayItem {
        let category: AgentConversationReplayCategory
        let line: String
        let unboundedLineUTF8Bytes: Int
        let omissionPriority: BoundedReplayOmissionPriority?
        let emittedToolArgumentCharacters: Int
        let toolArgumentsWereTruncated: Bool
    }

    package static func buildConversationHistory(
        from transcript: AgentTranscript,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        renderUserMessage: ((AgentTranscriptRequestAnchor) -> String)? = nil
    ) -> String {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let serialization = serializeConversationHistory(
            from: transcript,
            renderUserMessage: renderUserMessage,
            policy: .equivalent
        )
        #if DEBUG
            if perfRecorder.isEnabled {
                let metrics = serialization.metrics
                var fields: [String: String] = [
                    "mode": metrics.mode.rawValue,
                    "turnCount": String(metrics.turnCount),
                    "examinedRowCount": String(metrics.examinedRowCount),
                    "unboundedOutputUTF8Bytes": String(metrics.unboundedOutputUTF8Bytes),
                    "outputUTF8Bytes": String(metrics.outputUTF8Bytes),
                    "userAuthoredUTF8Bytes": String(metrics.userAuthoredUTF8Bytes),
                    "originalToolArgumentCharacters": String(metrics.originalToolArgumentCharacters),
                    "emittedToolArgumentCharacters": String(metrics.emittedToolArgumentCharacters),
                    "truncatedToolCallCount": String(metrics.truncatedToolCallCount),
                    "omittedRowCount": String(metrics.omittedRowCount),
                    "essentialOverflowUTF8Bytes": String(metrics.essentialOverflowUTF8Bytes),
                    "finalOverBudgetUTF8Bytes": String(metrics.finalOverBudgetUTF8Bytes)
                ]
                for category in AgentConversationReplayCategory.allCases {
                    let categoryMetrics = metrics.categories[category] ?? .init()
                    fields["\(category.rawValue).examined"] = String(categoryMetrics.examinedCount)
                    fields["\(category.rawValue).emitted"] = String(categoryMetrics.emittedCount)
                    fields["\(category.rawValue).omitted"] = String(categoryMetrics.omittedCount)
                    fields["\(category.rawValue).unboundedUTF8Bytes"] = String(categoryMetrics.unboundedUTF8Bytes)
                    fields["\(category.rawValue).emittedUTF8Bytes"] = String(categoryMetrics.emittedUTF8Bytes)
                }
                perfRecorder.recordConversationReplay(.init(
                    mode: metrics.mode.rawValue,
                    fields: fields,
                    truncatedToolCallCount: metrics.truncatedToolCallCount,
                    omittedRowCount: metrics.omittedRowCount,
                    essentialOverflowUTF8Bytes: metrics.essentialOverflowUTF8Bytes
                ), startMS: startMS)
            }
        #endif
        return serialization.text
    }

    package static func serializeConversationHistory(
        from transcript: AgentTranscript,
        renderUserMessage: ((AgentTranscriptRequestAnchor) -> String)? = nil,
        policy: AgentConversationReplayPolicy = .equivalent
    ) -> AgentConversationReplaySerialization {
        switch policy {
        case .equivalent:
            serializeEquivalentConversationHistory(
                from: transcript,
                renderUserMessage: renderUserMessage
            )
        case let .bounded(budget):
            serializeBoundedConversationHistory(
                from: transcript,
                renderUserMessage: renderUserMessage,
                budget: budget
            )
        }
    }

    static func serializeEquivalentConversationHistory(
        from transcript: AgentTranscript,
        renderUserMessage: ((AgentTranscriptRequestAnchor) -> String)?
    ) -> AgentConversationReplaySerialization {
        var writer = ConversationReplayWriter()
        var categories = emptyConversationReplayCategoryMetrics()
        var examinedRowCount = 0
        var userAuthoredUTF8Bytes = 0
        var toolArgumentCharacters = 0

        func recordLine(
            _ line: String,
            category: AgentConversationReplayCategory,
            writer: inout ConversationReplayWriter,
            categories: inout [AgentConversationReplayCategory: AgentConversationReplayCategoryMetrics]
        ) {
            writer.appendLine(line)
            var metrics = categories[category] ?? .init()
            metrics.emittedCount += 1
            metrics.unboundedUTF8Bytes += line.utf8.count
            metrics.emittedUTF8Bytes += line.utf8.count
            categories[category] = metrics
        }

        for turn in transcript.turns {
            if let request = turn.request {
                let line = replayUserLine(
                    request,
                    renderUserMessage: renderUserMessage,
                    examinedRowCount: &examinedRowCount,
                    userAuthoredUTF8Bytes: &userAuthoredUTF8Bytes,
                    categories: &categories
                )
                recordLine(
                    line,
                    category: .user,
                    writer: &writer,
                    categories: &categories
                )
            }
            for activity in renderableRows(for: turn, includeArchivedPresentation: true) {
                guard admitReplayActivity(activity, examinedRowCount: &examinedRowCount, categories: &categories) else { continue }
                switch activity.kind {
                case .assistant, .assistantInline:
                    if AgentDisplayableText.hasDisplayableBody(activity.text) {
                        let trimmed = activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        recordLine(
                            "<assistant>\(trimmed)</assistant>",
                            category: .assistant,
                            writer: &writer,
                            categories: &categories
                        )
                    }
                case .toolCall:
                    if let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(activity.toolName) {
                        let args = activity.toolArgsJSON ?? ""
                        toolArgumentCharacters += args.count
                        let line = args.isEmpty
                            ? "<tool_call name=\"\(toolName)\"/>"
                            : "<tool_call name=\"\(toolName)\">\(args)</tool_call>"
                        recordLine(
                            line,
                            category: .toolCall,
                            writer: &writer,
                            categories: &categories
                        )
                    }
                case .toolResult:
                    if let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(activity.toolName) {
                        recordLine(
                            "<tool_result name=\"\(toolName)\"/>",
                            category: .toolResult,
                            writer: &writer,
                            categories: &categories
                        )
                    }
                case .system:
                    recordLine(
                        "<system>\(activity.text)</system>",
                        category: .system,
                        writer: &writer,
                        categories: &categories
                    )
                case .error:
                    recordLine(
                        "<error>\(activity.text)</error>",
                        category: .error,
                        writer: &writer,
                        categories: &categories
                    )
                case .user, .thinking:
                    break
                }
            }
        }

        return AgentConversationReplaySerialization(
            text: writer.text,
            metrics: AgentConversationReplayMetrics(
                mode: .equivalent,
                turnCount: transcript.turns.count,
                examinedRowCount: examinedRowCount,
                unboundedOutputUTF8Bytes: writer.utf8ByteCount,
                outputUTF8Bytes: writer.utf8ByteCount,
                userAuthoredUTF8Bytes: userAuthoredUTF8Bytes,
                originalToolArgumentCharacters: toolArgumentCharacters,
                emittedToolArgumentCharacters: toolArgumentCharacters,
                truncatedToolCallCount: 0,
                omittedRowCount: 0,
                essentialOverflowUTF8Bytes: 0,
                finalOverBudgetUTF8Bytes: 0,
                categories: categories
            )
        )
    }

    static func serializeBoundedConversationHistory(
        from transcript: AgentTranscript,
        renderUserMessage: ((AgentTranscriptRequestAnchor) -> String)?,
        budget: AgentConversationReplayBudget
    ) -> AgentConversationReplaySerialization {
        var items: [BoundedReplayItem] = []
        var categories = emptyConversationReplayCategoryMetrics()
        var examinedRowCount = 0
        var userAuthoredUTF8Bytes = 0
        var originalToolArgumentCharacters = 0
        var truncatedToolCallCount = 0

        func appendItem(_ item: BoundedReplayItem) {
            items.append(item)
            var metrics = categories[item.category] ?? .init()
            metrics.emittedCount += 1
            metrics.unboundedUTF8Bytes += item.unboundedLineUTF8Bytes
            categories[item.category] = metrics
        }

        for turn in transcript.turns {
            if let request = turn.request {
                let line = replayUserLine(
                    request,
                    renderUserMessage: renderUserMessage,
                    examinedRowCount: &examinedRowCount,
                    userAuthoredUTF8Bytes: &userAuthoredUTF8Bytes,
                    categories: &categories
                )
                appendItem(BoundedReplayItem(
                    category: .user,
                    line: line,
                    unboundedLineUTF8Bytes: line.utf8.count,
                    omissionPriority: nil,
                    emittedToolArgumentCharacters: 0,
                    toolArgumentsWereTruncated: false
                ))
            }

            let rows = renderableRows(for: turn, includeArchivedPresentation: true)
            let conclusionAssistantID = rows.last(where: { activity in
                !AgentTranscriptToolVisibilityPolicy.shouldSuppressRow(activity) &&
                    (activity.kind == .assistant || activity.kind == .assistantInline) &&
                    AgentDisplayableText.hasDisplayableBody(activity.text)
            })?.id

            for activity in rows {
                guard admitReplayActivity(activity, examinedRowCount: &examinedRowCount, categories: &categories) else { continue }

                switch activity.kind {
                case .assistant, .assistantInline:
                    guard AgentDisplayableText.hasDisplayableBody(activity.text) else { continue }
                    let trimmed = activity.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let line = "<assistant>\(trimmed)</assistant>"
                    appendItem(BoundedReplayItem(
                        category: .assistant,
                        line: line,
                        unboundedLineUTF8Bytes: line.utf8.count,
                        omissionPriority: activity.id == conclusionAssistantID ? .conclusionAssistant : .intermediateAssistant,
                        emittedToolArgumentCharacters: 0,
                        toolArgumentsWereTruncated: false
                    ))
                case .toolCall:
                    guard let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(activity.toolName) else { continue }
                    let args = activity.toolArgsJSON ?? ""
                    let originalCharacterCount = args.count
                    originalToolArgumentCharacters += originalCharacterCount
                    let emittedPrefix = String(args.prefix(budget.maxToolArgumentCharacters))
                    let omittedCharacterCount = max(0, originalCharacterCount - emittedPrefix.count)
                    let emittedArgs: String = if omittedCharacterCount > 0 {
                        emittedPrefix + conversationReplayToolArgumentTruncationMarker(
                            omittedCharacterCount: omittedCharacterCount
                        )
                    } else {
                        args
                    }
                    let line = emittedArgs.isEmpty
                        ? "<tool_call name=\"\(toolName)\"/>"
                        : "<tool_call name=\"\(toolName)\">\(emittedArgs)</tool_call>"
                    let unboundedLine = args.isEmpty
                        ? "<tool_call name=\"\(toolName)\"/>"
                        : "<tool_call name=\"\(toolName)\">\(args)</tool_call>"
                    appendItem(BoundedReplayItem(
                        category: .toolCall,
                        line: line,
                        unboundedLineUTF8Bytes: unboundedLine.utf8.count,
                        omissionPriority: .toolCall,
                        emittedToolArgumentCharacters: emittedPrefix.count,
                        toolArgumentsWereTruncated: omittedCharacterCount > 0
                    ))
                case .toolResult:
                    guard let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(activity.toolName) else { continue }
                    let line = "<tool_result name=\"\(toolName)\"/>"
                    appendItem(BoundedReplayItem(
                        category: .toolResult,
                        line: line,
                        unboundedLineUTF8Bytes: line.utf8.count,
                        omissionPriority: .toolResult,
                        emittedToolArgumentCharacters: 0,
                        toolArgumentsWereTruncated: false
                    ))
                case .system:
                    let line = "<system>\(activity.text)</system>"
                    appendItem(BoundedReplayItem(
                        category: .system,
                        line: line,
                        unboundedLineUTF8Bytes: line.utf8.count,
                        omissionPriority: .context,
                        emittedToolArgumentCharacters: 0,
                        toolArgumentsWereTruncated: false
                    ))
                case .error:
                    let line = "<error>\(activity.text)</error>"
                    appendItem(BoundedReplayItem(
                        category: .error,
                        line: line,
                        unboundedLineUTF8Bytes: line.utf8.count,
                        omissionPriority: .context,
                        emittedToolArgumentCharacters: 0,
                        toolArgumentsWereTruncated: false
                    ))
                case .user, .thinking:
                    break
                }
            }
        }

        let unboundedOutputUTF8Bytes = conversationReplayOutputUTF8Bytes(
            lineUTF8Bytes: items.map(\.unboundedLineUTF8Bytes)
        )
        let userLineUTF8Bytes = items
            .filter { $0.category == .user }
            .map(\.line.utf8.count)
        let essentialUserOutputUTF8Bytes = conversationReplayOutputUTF8Bytes(
            lineUTF8Bytes: userLineUTF8Bytes
        )
        let essentialOverflowUTF8Bytes = max(
            0,
            essentialUserOutputUTF8Bytes - budget.maxOutputUTF8Bytes
        )

        let omissionCandidates = items.indices
            .filter { items[$0].omissionPriority != nil }
            .sorted { lhs, rhs in
                let lhsPriority = items[lhs].omissionPriority?.rawValue ?? 0
                let rhsPriority = items[rhs].omissionPriority?.rawValue ?? 0
                if lhsPriority == rhsPriority {
                    return lhs < rhs
                }
                return lhsPriority > rhsPriority
            }

        var droppedIndices = Set<Int>()
        var retainedLineUTF8Bytes = items.reduce(0) { $0 + $1.line.utf8.count }
        var retainedLineCount = items.count

        func projectedOutputUTF8Bytes() -> Int {
            let omissionMarkerBytes = droppedIndices.isEmpty
                ? nil
                : conversationReplayOmissionMarker(omittedRowCount: droppedIndices.count).utf8.count
            let essentialMarkerBytes = essentialOverflowUTF8Bytes > 0
                ? conversationReplayEssentialOverflowMarker.utf8.count
                : nil
            let markerBytes = [omissionMarkerBytes, essentialMarkerBytes].compactMap(\.self)
            return conversationReplayOutputUTF8Bytes(
                totalLineUTF8Bytes: retainedLineUTF8Bytes + markerBytes.reduce(0, +),
                lineCount: retainedLineCount + markerBytes.count
            )
        }

        for index in omissionCandidates where projectedOutputUTF8Bytes() > budget.maxOutputUTF8Bytes {
            droppedIndices.insert(index)
            retainedLineUTF8Bytes -= items[index].line.utf8.count
            retainedLineCount -= 1
        }

        var writer = ConversationReplayWriter()
        var emittedToolArgumentCharacters = 0
        for (index, item) in items.enumerated() {
            var metrics = categories[item.category] ?? .init()
            if droppedIndices.contains(index) {
                metrics.emittedCount -= 1
                metrics.omittedCount += 1
            } else {
                writer.appendLine(item.line)
                metrics.emittedUTF8Bytes += item.line.utf8.count
                emittedToolArgumentCharacters += item.emittedToolArgumentCharacters
                if item.toolArgumentsWereTruncated {
                    truncatedToolCallCount += 1
                }
            }
            categories[item.category] = metrics
        }
        if !droppedIndices.isEmpty {
            writer.appendLine(conversationReplayOmissionMarker(omittedRowCount: droppedIndices.count))
        }
        if essentialOverflowUTF8Bytes > 0 {
            writer.appendLine(conversationReplayEssentialOverflowMarker)
        }

        return AgentConversationReplaySerialization(
            text: writer.text,
            metrics: AgentConversationReplayMetrics(
                mode: .bounded,
                turnCount: transcript.turns.count,
                examinedRowCount: examinedRowCount,
                unboundedOutputUTF8Bytes: unboundedOutputUTF8Bytes,
                outputUTF8Bytes: writer.utf8ByteCount,
                userAuthoredUTF8Bytes: userAuthoredUTF8Bytes,
                originalToolArgumentCharacters: originalToolArgumentCharacters,
                emittedToolArgumentCharacters: emittedToolArgumentCharacters,
                truncatedToolCallCount: truncatedToolCallCount,
                omittedRowCount: droppedIndices.count,
                essentialOverflowUTF8Bytes: essentialOverflowUTF8Bytes,
                finalOverBudgetUTF8Bytes: max(0, writer.utf8ByteCount - budget.maxOutputUTF8Bytes),
                categories: categories
            )
        )
    }

    static func replayUserLine(
        _ request: AgentTranscriptRequestAnchor,
        renderUserMessage: ((AgentTranscriptRequestAnchor) -> String)?,
        examinedRowCount: inout Int,
        userAuthoredUTF8Bytes: inout Int,
        categories: inout [AgentConversationReplayCategory: AgentConversationReplayCategoryMetrics]
    ) -> String {
        examinedRowCount += 1
        var metrics = categories[.user] ?? .init()
        metrics.examinedCount += 1
        categories[.user] = metrics
        let rendered = renderUserMessage?(request) ?? request.text
        userAuthoredUTF8Bytes += rendered.utf8.count
        return "<user>\(rendered)</user>"
    }

    static func admitReplayActivity(
        _ activity: AgentChatItem,
        examinedRowCount: inout Int,
        categories: inout [AgentConversationReplayCategory: AgentConversationReplayCategoryMetrics]
    ) -> Bool {
        guard activity.kind != .user else { return false }
        examinedRowCount += 1
        guard let category = conversationReplayCategory(for: activity.kind) else { return false }
        var metrics = categories[category] ?? .init()
        metrics.examinedCount += 1
        categories[category] = metrics
        return !AgentTranscriptToolVisibilityPolicy.shouldSuppressRow(activity)
    }

    static func emptyConversationReplayCategoryMetrics() -> [AgentConversationReplayCategory: AgentConversationReplayCategoryMetrics] {
        Dictionary(uniqueKeysWithValues: AgentConversationReplayCategory.allCases.map { ($0, .init()) })
    }

    static func conversationReplayCategory(
        for kind: AgentChatItemKind
    ) -> AgentConversationReplayCategory? {
        switch kind {
        case .user: .user
        case .assistant, .assistantInline: .assistant
        case .toolCall: .toolCall
        case .toolResult: .toolResult
        case .system: .system
        case .error: .error
        case .thinking: nil
        }
    }

    static func conversationReplayOutputUTF8Bytes(lineUTF8Bytes: [Int]) -> Int {
        conversationReplayOutputUTF8Bytes(
            totalLineUTF8Bytes: lineUTF8Bytes.reduce(0, +),
            lineCount: lineUTF8Bytes.count
        )
    }

    static func conversationReplayOutputUTF8Bytes(
        totalLineUTF8Bytes: Int,
        lineCount: Int
    ) -> Int {
        totalLineUTF8Bytes + max(0, lineCount - 1)
    }

    static func conversationReplayToolArgumentTruncationMarker(
        omittedCharacterCount: Int
    ) -> String {
        "[replay_tool_arguments_truncated omitted_characters=\(omittedCharacterCount)]"
    }

    static func conversationReplayOmissionMarker(omittedRowCount: Int) -> String {
        "<system>[replay_rows_omitted count=\(omittedRowCount)]</system>"
    }

    static let conversationReplayEssentialOverflowMarker =
        "<system>[replay_budget_exceeded_by_user_text user_text_preserved=true]</system>"

    // MARK: - Fork Transcript XML (priority-based budget)

    /// Drop-priority tiers for fork transcript items (higher number = dropped first).
    enum ForkItemDropPriority: Int, Comparable {
        /// User messages, conclusion assistant messages (last assistant per turn), and
        /// recovery diagnostics.
        case essential = 0
        /// System summaries and error messages.
        case context = 1
        /// Non-conclusion assistant messages (intermediate narration that survived earlier filtering).
        case supplemental = 2
        /// Tool call previews — lowest priority, dropped first.
        case toolCall = 3

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    struct ForkItem {
        enum Payload {
            case tagged(tag: String, text: String)
            case rawXML(String)
        }

        let pos: Int
        let payload: Payload
        let dropPriority: ForkItemDropPriority
        let turnID: UUID?
    }

    package static func buildForkTranscriptXML(
        from transcript: AgentTranscript,
        upToRowID: UUID? = nil,
        maxTranscriptItems: Int = 200,
        maxToolArgsCharacters: Int = 2000,
        preserveIntermediateAssistantNarration: Bool = false
    ) -> String {
        let entries = handoffExportEntries(
            from: transcript,
            upToRowID: upToRowID,
            preserveIntermediateAssistantNarration: preserveIntermediateAssistantNarration
        )
        logHandoffDebug("buildForkTranscriptXML entries=\(entries.count) transcriptTurns=\(transcript.turns.count) upToRowID=\(upToRowID?.uuidString ?? "nil") preserveIntermediateAssistantNarration=\(preserveIntermediateAssistantNarration)")

        // --- Phase 1: Flatten entries into prioritized fork items ---

        // First pass: identify conclusion assistant entries (last assistant per turn).
        var lastAssistantIndexByTurn: [UUID: Int] = [:]
        var flatIndex = 0
        for entry in entries {
            for row in entry.xmlItems {
                if row.hasDisplayableAssistantBody,
                   let turnID = entry.turnID
                {
                    lastAssistantIndexByTurn[turnID] = flatIndex
                }
                flatIndex += 1
            }
        }
        let conclusionIndices = Set(lastAssistantIndexByTurn.values)

        // Second pass: build fork items with priorities.
        var forkItems: [ForkItem] = []
        flatIndex = 0
        var pos = 0
        for entry in entries {
            let tid = entry.turnID
            for row in entry.xmlItems {
                defer { flatIndex += 1 }
                switch row.kind {
                case .user:
                    forkItems.append(ForkItem(pos: pos, payload: .tagged(tag: "user", text: row.text), dropPriority: .essential, turnID: tid))
                    pos += 1
                case .assistant, .assistantInline:
                    guard row.hasDisplayableAssistantBody else { continue }
                    let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isConclusion = conclusionIndices.contains(flatIndex)
                    forkItems.append(ForkItem(pos: pos, payload: .tagged(tag: "assistant", text: trimmed), dropPriority: isConclusion ? .essential : .supplemental, turnID: tid))
                    pos += 1
                case .system:
                    let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    // Recovery diagnostics are the last survivors of per-item budget
                    // trimming (dropped only with their whole turn in step 2): they are
                    // the only durable record of a provider-thread transition.
                    let dropPriority: ForkItemDropPriority = row.recoveryDiagnostic == nil ? .context : .essential
                    forkItems.append(ForkItem(pos: pos, payload: .tagged(tag: "system", text: trimmed), dropPriority: dropPriority, turnID: tid))
                    pos += 1
                case .error:
                    let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    forkItems.append(ForkItem(pos: pos, payload: .tagged(tag: "error", text: trimmed), dropPriority: .context, turnID: tid))
                    pos += 1
                case .toolCall:
                    guard !AgentTranscriptToolVisibilityPolicy.shouldSuppressRow(row),
                          let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(row.toolName) else { continue }
                    let args = truncateArgs(row.toolArgsJSON, max: maxToolArgsCharacters)
                    let name = escapeTranscriptXML(toolName, attribute: true)
                    let xml = args.isEmpty
                        ? "<tool_call name=\"\(name)\"/>"
                        : "<tool_call name=\"\(name)\">\(escapeTranscriptXML(args))</tool_call>"
                    forkItems.append(ForkItem(pos: pos, payload: .rawXML(xml), dropPriority: .toolCall, turnID: tid))
                    pos += 1
                case .toolResult, .thinking:
                    break
                }
            }
        }

        /// --- Phase 2: Fit within budget by dropping lowest-importance items first ---
        ///
        /// Non-essential tiers (toolCall, supplemental, context) are dropped individually,
        /// oldest first. Essential items are dropped in turn-groups so a user prompt is
        /// never orphaned from its conclusion assistant (or vice versa).
        func renderedOutputCount(excluding dropIndices: Set<Int>) -> Int {
            var count = 0
            var lastWasSystem = false
            for (index, item) in forkItems.enumerated() where !dropIndices.contains(index) {
                switch item.payload {
                case let .tagged(tag, _):
                    if tag == "system", lastWasSystem {
                        continue
                    }
                    count += 1
                    lastWasSystem = (tag == "system")
                case .rawXML:
                    count += 1
                    lastWasSystem = false
                }
            }
            return count
        }

        var surviving = forkItems
        var droppedCount = 0
        let initialRenderedCount = renderedOutputCount(excluding: [])
        var survivingRenderedCount = initialRenderedCount
        if initialRenderedCount > maxTranscriptItems {
            // Step 1: Drop non-essential items oldest-first by tier.
            let nonEssentialSorted = forkItems.indices
                .filter { forkItems[$0].dropPriority != .essential }
                .sorted { a, b in
                    if forkItems[a].dropPriority != forkItems[b].dropPriority {
                        return forkItems[a].dropPriority > forkItems[b].dropPriority
                    }
                    return a < b
                }
            var dropIndices = Set<Int>()
            var currentRendered = initialRenderedCount
            for idx in nonEssentialSorted {
                dropIndices.insert(idx)
                currentRendered = renderedOutputCount(excluding: dropIndices)
                if currentRendered <= maxTranscriptItems {
                    break
                }
            }

            // Step 2: If still over budget, drop essential items in whole-turn groups
            // (oldest turns first) so user+conclusion pairs stay together.
            if currentRendered > maxTranscriptItems {
                // Group essential indices by turnID, ordered by first appearance.
                var turnOrder: [UUID] = []
                var essentialByTurn: [UUID: [Int]] = [:]
                for idx in forkItems.indices where forkItems[idx].dropPriority == .essential {
                    guard let turnID = forkItems[idx].turnID else { continue }
                    if essentialByTurn[turnID] == nil {
                        turnOrder.append(turnID)
                    }
                    essentialByTurn[turnID, default: []].append(idx)
                }
                for turnID in turnOrder {
                    guard currentRendered > maxTranscriptItems else { break }
                    for idx in essentialByTurn[turnID, default: []] {
                        dropIndices.insert(idx)
                    }
                    currentRendered = renderedOutputCount(excluding: dropIndices)
                }
            }

            droppedCount = dropIndices.count
            survivingRenderedCount = currentRendered
            surviving = forkItems.enumerated().compactMap { i, item in
                dropIndices.contains(i) ? nil : item
            }
        }

        logHandoffDebug("buildForkTranscriptXML items=\(forkItems.count) rendered=\(initialRenderedCount) surviving=\(surviving.count) survivingRendered=\(survivingRenderedCount) dropped=\(droppedCount)")

        // --- Phase 3: Render survivors in chronological order ---
        enum ForkTranscriptOutput {
            case tagged(tag: String, text: String)
            case rawXML(String)
        }
        var outputs: [ForkTranscriptOutput] = []
        func appendOutput(_ output: ForkTranscriptOutput) {
            switch output {
            case let .tagged(tag, text):
                if tag == "system",
                   case let .tagged(lastTag, lastText)? = outputs.last,
                   lastTag == "system"
                {
                    outputs[outputs.count - 1] = .tagged(tag: "system", text: lastText + "\n" + text)
                } else {
                    outputs.append(.tagged(tag: tag, text: text))
                }
            case .rawXML:
                outputs.append(output)
            }
        }

        for item in surviving {
            switch item.payload {
            case let .tagged(tag, text):
                appendOutput(.tagged(tag: tag, text: text))
            case let .rawXML(xml):
                appendOutput(.rawXML(xml))
            }
        }

        var lines = ["<transcript>"]
        for output in outputs {
            switch output {
            case let .tagged(tag, text):
                lines.append("<\(tag)>\(escapeTranscriptXML(text))</\(tag)>")
            case let .rawXML(xml):
                lines.append(xml)
            }
        }
        if droppedCount > 0 {
            lines.append("<note>\(droppedCount) item\(droppedCount == 1 ? "" : "s") omitted to fit \(maxTranscriptItems) item budget.</note>")
        }
        lines.append("</transcript>")
        return lines.joined(separator: "\n")
    }

    /// Encode dynamic XML fields. XML 1.0 cannot represent disallowed scalars
    /// even as numeric references, so substitute a visible replacement in the export.
    static func escapeTranscriptXML(_ text: String, attribute: Bool = false) -> String {
        var escaped = String()
        escaped.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x26: escaped += "&amp;"
            case 0x3C: escaped += "&lt;"
            case 0x3E: escaped += "&gt;"
            case 0x22 where attribute: escaped += "&quot;"
            case 0x9 where attribute: escaped += "&#9;"
            case 0xA where attribute: escaped += "&#10;"
            case 0xD: escaped += "&#13;"
            case 0x9, 0xA, 0x20 ... 0xD7FF, 0xE000 ... 0xFFFD, 0x10000 ... 0x10FFFF:
                escaped.unicodeScalars.append(scalar)
            default:
                escaped += "\u{FFFD}"
            }
        }
        return escaped
    }

    /// Builds a spartan XML transcript for MCP log monitoring.
    ///
    /// This reuses the handoff export/projection pipeline for consistency and bounded
    /// output, but preserves intermediate assistant narration so `get_log` remains a
    /// faithful chronological monitor unless entries are explicitly dropped by budget.
    package static func buildSpartanLogXML(
        from transcript: AgentTranscript,
        maxTranscriptItems: Int = 200,
        maxToolArgsCharacters: Int = 2000
    ) -> String {
        buildForkTranscriptXML(
            from: transcript,
            maxTranscriptItems: maxTranscriptItems,
            maxToolArgsCharacters: maxToolArgsCharacters,
            preserveIntermediateAssistantNarration: true
        )
    }

    package static func buildHandoffTranscriptItems(from transcript: AgentTranscript, upToRowID: UUID) -> [AgentChatItem] {
        handoffExportEntries(from: transcript, upToRowID: upToRowID).compactMap(\.migratedItem).enumerated().map { index, item in
            var copy = item
            copy.isStreaming = false
            copy.sequenceIndex = index
            return copy
        }
    }

    /// Returns true when `rowID` belongs to the same projected row universe accepted
    /// by handoff export cutoff handling. This intentionally checks the materialized
    /// handoff projection (including hidden grouped-history activity IDs), rather
    /// than the raw/full transcript rows.
    package static func isValidHandoffExportCutoffRowID(_ rowID: UUID, in transcript: AgentTranscript) -> Bool {
        handoffExportCutoffRowIDs(from: transcript).contains(rowID)
    }

    static func handoffExportCutoffRowIDs(from transcript: AgentTranscript) -> Set<UUID> {
        let materialized = AgentTranscriptPolicyPipeline.handoffTranscript(
            from: transcript,
            upToRowID: nil
        )
        let projection = materialized.projection
        let blocks = projection.archivedBlocks + projection.workingBlocks
        var rowIDs = Set<UUID>()
        for block in blocks {
            if block.kind == .groupedHistory {
                rowIDs.formUnion(block.activityIDs)
            } else if block.kind == .standaloneTool {
                rowIDs.formUnion(block.rows.map(\.id))
            } else {
                rowIDs.formUnion(block.rows.lazy.filter { $0.kind != .thinking }.map(\.id))
            }
        }
        return rowIDs
    }

    struct HandoffExportEntry {
        let migratedItem: AgentChatItem?
        let sourceRowID: UUID?
        let xmlItems: [AgentChatItem]
        let turnID: UUID?
        /// True when this entry represents tool activity (raw tool call or grouped history summary).
        /// Used by the intermediate-assistant filter to detect tool boundaries.
        let isToolBoundary: Bool
    }

    /// Returns the turns included in a handoff export, sliced at the turn containing `upToRowID`.
    /// If `upToRowID` is nil, all turns are included.
    package static func turnsForExport(
        from transcript: AgentTranscript,
        upToRowID: UUID?
    ) -> [AgentTranscriptTurn] {
        guard let upToRowID else { return transcript.turns }
        // Find the turn that contains the target row and include it and all prior turns.
        // Check activity IDs, request IDs, and compacted summary IDs so we don't miss
        // synthetic rows from already-compacted turns.
        for (index, turn) in transcript.turns.enumerated() {
            var rowIDs = turn.allActivities.map(\.id)
            if let requestID = turn.request?.id {
                rowIDs.append(requestID)
            }
            if let summaryItemID = turn.summary?.middleSummaryItemID {
                rowIDs.append(summaryItemID)
            }
            if let diagnostics = turn.summary?.normalizedRecoveryDiagnostics {
                rowIDs.append(contentsOf: diagnostics.map(\.id))
            }
            if turn.conclusionActivityID == nil, turn.summary != nil {
                rowIDs.append(deterministicConclusionItemID(for: turn.id))
            }
            if rowIDs.contains(upToRowID) {
                return Array(transcript.turns.prefix(through: index))
            }
        }
        // Row not found — fall back to full transcript.
        return transcript.turns
    }

    static func handoffExportEntries(
        from transcript: AgentTranscript,
        upToRowID: UUID?,
        preserveIntermediateAssistantNarration: Bool = false
    ) -> [HandoffExportEntry] {
        let materialized = AgentTranscriptPolicyPipeline.handoffTranscript(
            from: transcript,
            upToRowID: upToRowID
        )
        let projection = materialized.projection
        let blocks = projection.archivedBlocks + projection.workingBlocks
        // Build turn lookup for rewriting baked summary text in handoff.
        // Use uniquingKeysWith to tolerate duplicate turn IDs without crashing;
        // keep the first occurrence when duplicates are present.
        let turnsByID = Dictionary(materialized.transcript.turns.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Collect collapsedSummary structs by turnID so we can reformat baked system rows
        var collapsedSummaryByTurnID: [UUID: AgentTranscriptGroupedHistorySummary] = [:]
        for turn in materialized.transcript.turns {
            for span in turn.responseSpans {
                if let cs = span.collapsedSummary {
                    collapsedSummaryByTurnID[turn.id] = cs
                    break
                }
            }
        }
        logHandoffDebug("handoffExportEntries blocks=\(blocks.count) archived=\(projection.archivedBlocks.count) working=\(projection.workingBlocks.count)")
        var entries: [HandoffExportEntry] = []
        for block in blocks {
            logHandoffDebug("block kind=\(block.kind) rows=\(block.rows.count) groupedSections=\(block.groupedHistory?.sections.count ?? 0) activityIDs=\(block.activityIDs.count)")
            if block.kind == .groupedHistory {
                if let summary = block.groupedHistory?.summary,
                   let summaryItem = groupedHistorySummaryItem(for: block, summary: summary, turnStart: turnsByID[block.turnID]?.startedAt)
                {
                    logHandoffDebug("groupedHistory summary hiddenTools=\(summary.hiddenToolCardCount) hiddenAssistant=\(summary.hiddenAssistantCount) hiddenProgress=\(summary.hiddenProgressCount) hiddenNotes=\(summary.hiddenNoteCount)")
                    entries.append(HandoffExportEntry(
                        migratedItem: summaryItem,
                        sourceRowID: nil,
                        xmlItems: [summaryItem],
                        turnID: block.turnID,
                        isToolBoundary: true
                    ))
                }

                if let upToRowID,
                   block.activityIDs.contains(upToRowID)
                {
                    logHandoffDebug("cutoff matched hidden groupedHistory activity currentEntries=\(entries.count)")
                    return filterHandoffEntries(
                        entries,
                        preserveIntermediateAssistantNarration: preserveIntermediateAssistantNarration
                    )
                }
            }
            // Standalone tool blocks only have .toolResult rows (no .toolCall rows).
            // For XML export, synthesize a <tool_call> preview from the result metadata.
            // For transcript migration, preserve the completion/result state, but use the
            // same sanitized tool-result shape we persist rather than the full live payload.
            if block.kind == .standaloneTool {
                let migratedToolRow = handoffMigratedStandaloneToolItem(for: block)
                let toolPreviewItem = groupedHistoryToolPreviewItem(for: block)
                if let toolPreviewItem {
                    logHandoffDebug("standaloneTool synthesized toolCall tool=\(toolPreviewItem.toolName ?? "nil")")
                }
                if migratedToolRow != nil || toolPreviewItem != nil {
                    entries.append(HandoffExportEntry(
                        migratedItem: migratedToolRow,
                        sourceRowID: migratedToolRow?.id ?? block.rows.first?.id,
                        xmlItems: toolPreviewItem.map { [$0] } ?? [],
                        turnID: block.turnID,
                        isToolBoundary: true
                    ))
                }
                if let upToRowID, block.rows.contains(where: { $0.id == upToRowID }) {
                    logHandoffDebug("cutoff matched standaloneTool block currentEntries=\(entries.count)")
                    return filterHandoffEntries(
                        entries,
                        preserveIntermediateAssistantNarration: preserveIntermediateAssistantNarration
                    )
                }
                continue
            }
            for row in block.rows.sorted(by: { exportRowOrder(lhs: $0, rhs: $1) }) {
                if AgentTranscriptToolVisibilityPolicy.shouldSuppressRow(row) {
                    continue
                }
                if row.kind == .thinking {
                    continue
                }
                // Rewrite baked system summary rows with handoff-friendly text. Only the
                // generated middle-summary row is rewritten — genuine `.system` rows
                // (e.g. recovery notices) keep their text.
                let emittedRow: AgentChatItem
                let isSummaryRow: Bool
                if row.kind == .system,
                   row.id == turnsByID[block.turnID]?.summary?.middleSummaryItemID
                {
                    let handoffText: String? = {
                        // Prefer collapsedSummary with toolSummary (has tool names, narration)
                        if let cs = collapsedSummaryByTurnID[block.turnID],
                           cs.toolSummary != nil
                        {
                            return AgentTranscriptSummaryTextFormatter.groupedHistoryHandoffText(summary: cs)
                        }
                        // Fall back to turn summary if it has tool data
                        if let turn = turnsByID[block.turnID],
                           let summary = turn.summary,
                           !summary.notableToolNames.isEmpty
                        {
                            return handoffMiddleSummaryText(from: summary)
                        }
                        // No quality data — keep original text as-is
                        return nil
                    }()
                    if let handoffText {
                        var rewritten = row
                        rewritten.text = handoffText
                        emittedRow = rewritten
                        isSummaryRow = true
                    } else {
                        emittedRow = row
                        isSummaryRow = false
                    }
                } else {
                    emittedRow = row
                    isSummaryRow = false
                }
                entries.append(HandoffExportEntry(
                    migratedItem: emittedRow,
                    sourceRowID: row.id,
                    xmlItems: [emittedRow],
                    turnID: block.turnID,
                    isToolBoundary: row.kind == .toolCall || isSummaryRow
                ))
                if let upToRowID, row.id == upToRowID {
                    logHandoffDebug("cutoff matched row kind=\(row.kind) seq=\(row.sequenceIndex) currentEntries=\(entries.count)")
                    return filterHandoffEntries(
                        entries,
                        preserveIntermediateAssistantNarration: preserveIntermediateAssistantNarration
                    )
                }
            }
        }
        return filterHandoffEntries(
            entries,
            preserveIntermediateAssistantNarration: preserveIntermediateAssistantNarration
        )
    }

    // MARK: - Handoff Entry Filtering

    /// Post-processes handoff entries to reduce noise in the exported transcript.
    /// 1. Drops summary-only tool results (no actionable content)
    /// 2. Drops internal diagnostic error items ([ede_diagnostic] prefix)
    /// 3. Filters intermediate assistant narration within each turn unless log export requests faithful narration
    static func filterHandoffEntries(
        _ entries: [HandoffExportEntry],
        preserveIntermediateAssistantNarration: Bool = false
    ) -> [HandoffExportEntry] {
        // Pass 1: Drop summary-only tool results and diagnostic errors
        let itemFiltered = entries.filter { entry in
            guard let item = entry.xmlItems.first else { return true }
            // Drop [ede_diagnostic] error items
            if item.kind == .error,
               item.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[ede_diagnostic]")
            {
                return false
            }
            // Drop summary-only tool results
            if item.kind == .toolResult, isSummaryOnlyToolResult(item) {
                return false
            }
            return true
        }
        // Pass 2: Filter intermediate assistant narration per turn for compact handoff.
        guard !preserveIntermediateAssistantNarration else { return itemFiltered }
        return filterIntermediateAssistantNarration(itemFiltered)
    }

    static func isSummaryOnlyToolResult(_ item: AgentChatItem) -> Bool {
        guard item.kind == .toolResult else { return false }
        guard let json = item.toolResultJSON ?? (item.text.isEmpty ? nil : item.text) else { return false }
        return json.contains("\"summary_only\":true") || json.contains("\"summary_only\": true")
    }

    /// Filters intermediate assistant narration within each turn.
    ///
    /// Within a turn's sequence, assistant messages are classified by position relative
    /// to tool call boundaries:
    /// - First assistant (before any tools): kept (sets intent)
    /// - Intermediate (tools before, not the last assistant): dropped
    /// - Last intermediate: truncated (~1 line)
    /// - Last assistant in turn: kept in full (conclusion)
    static func filterIntermediateAssistantNarration(_ entries: [HandoffExportEntry]) -> [HandoffExportEntry] {
        // Group entry indices by turnID
        var turnSegments: [[Int]] = []
        var currentTurnID: UUID?
        var currentSegment: [Int] = []
        for (index, entry) in entries.enumerated() {
            if entry.turnID != currentTurnID {
                if !currentSegment.isEmpty {
                    turnSegments.append(currentSegment)
                }
                currentTurnID = entry.turnID
                currentSegment = [index]
            } else {
                currentSegment.append(index)
            }
        }
        if !currentSegment.isEmpty {
            turnSegments.append(currentSegment)
        }

        var dropIndices = Set<Int>()
        var truncateIndices = Set<Int>()

        for segment in turnSegments {
            // Identify assistant and tool-call positions within this turn
            var assistantIndices: [Int] = []
            var toolBeforeSeen = false
            var hasToolBefore = Set<Int>()

            for i in segment {
                let entry = entries[i]
                if isDisplayableAssistantEntry(entry) {
                    assistantIndices.append(i)
                    if toolBeforeSeen {
                        hasToolBefore.insert(i)
                    }
                } else if entry.isToolBoundary {
                    toolBeforeSeen = true
                }
            }

            // Scan backwards to find which assistants have tools after them
            var toolAfterSeen = false
            var hasToolAfter = Set<Int>()
            for i in segment.reversed() {
                let entry = entries[i]
                if isDisplayableAssistantEntry(entry) {
                    if toolAfterSeen {
                        hasToolAfter.insert(i)
                    }
                } else if entry.isToolBoundary {
                    toolAfterSeen = true
                }
            }

            // Intermediate = has tool before AND is not the last assistant in the turn.
            // The last assistant is always the conclusion (kept in full).
            guard let lastAssistant = assistantIndices.last else { continue }
            let intermediates = assistantIndices.filter {
                hasToolBefore.contains($0) && $0 != lastAssistant
            }
            guard !intermediates.isEmpty else { continue }

            // Last intermediate gets truncated; all others are dropped
            for (offset, idx) in intermediates.enumerated() {
                if offset == intermediates.count - 1 {
                    truncateIndices.insert(idx)
                } else {
                    dropIndices.insert(idx)
                }
            }
        }

        guard !dropIndices.isEmpty || !truncateIndices.isEmpty else { return entries }

        logHandoffDebug("filterIntermediateAssistant dropped=\(dropIndices.count) truncated=\(truncateIndices.count)")
        return entries.enumerated().compactMap { index, entry in
            if dropIndices.contains(index) {
                return nil
            }
            if truncateIndices.contains(index) {
                return truncateAssistantEntry(entry)
            }
            return entry
        }
    }

    #if DEBUG
        package static func debugFilterIntermediateAssistantNarrationForTesting(_ rows: [AgentChatItem], turnID: UUID = UUID()) -> [AgentChatItem] {
            let entries = rows.map { row in
                HandoffExportEntry(
                    migratedItem: row,
                    sourceRowID: row.id,
                    xmlItems: [row],
                    turnID: turnID,
                    isToolBoundary: row.kind == .toolCall
                )
            }
            return filterIntermediateAssistantNarration(entries).flatMap(\.xmlItems)
        }
    #endif

    static func isDisplayableAssistantEntry(_ entry: HandoffExportEntry) -> Bool {
        guard let item = entry.xmlItems.first else { return false }
        return item.hasDisplayableAssistantBody
    }

    static func truncateAssistantEntry(_ entry: HandoffExportEntry) -> HandoffExportEntry {
        let truncatedItems = entry.xmlItems.map { item -> AgentChatItem in
            guard item.kind == .assistant || item.kind == .assistantInline else { return item }
            var copy = item
            copy.text = compactConclusionText(from: item.text) ?? ""
            return copy
        }
        var truncatedMigrated = entry.migratedItem
        if let mi = entry.migratedItem,
           mi.kind == .assistant || mi.kind == .assistantInline
        {
            truncatedMigrated = mi
            truncatedMigrated?.text = compactConclusionText(from: mi.text) ?? ""
        }
        return HandoffExportEntry(
            migratedItem: truncatedMigrated,
            sourceRowID: entry.sourceRowID,
            xmlItems: truncatedItems,
            turnID: entry.turnID,
            isToolBoundary: entry.isToolBoundary
        )
    }

    static func groupedHistorySummaryItem(
        for block: AgentTranscriptRenderBlock,
        summary: AgentTranscriptGroupedHistorySummary, turnStart: Date? = nil
    ) -> AgentChatItem? {
        let text = AgentTranscriptSummaryTextFormatter.groupedHistoryHandoffText(summary: summary)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let childRows = block.groupedHistory?.sections
            .flatMap(\.childBlocks)
            .flatMap(\.rows) ?? []
        let timestamp = childRows.map(\.timestamp).min() ?? turnStart ?? Date()
        let sequenceIndex = childRows.map(\.sequenceIndex).min() ?? Int.max
        return AgentChatItem(
            timestamp: timestamp,
            kind: .system,
            text: text,
            sequenceIndex: sequenceIndex,
            isStreaming: false
        )
    }

    /// Builds handoff-friendly text from a compacted turn summary (for middleSummary blocks).
    /// Mirrors the format of `groupedHistoryHandoffText`: title + narration + tool names.
    static func handoffMiddleSummaryText(from summary: AgentTranscriptTurnSummary) -> String {
        var parts: [String] = []
        // Title from tool semantic classification
        let semantic = ClusterToolCategory.summaryTitleSemantic(
            toolNames: summary.notableToolNames,
            toolNameCounts: [:],
            containsRunningWork: false
        )
        switch semantic {
        case .computerUse: parts.append("Computer Use · \(summary.toolCount) actions")
        case .running: parts.append("Running")
        case .exploredAndEdited: parts.append("Explored & edited")
        case .madeChanges: parts.append("Made changes")
        case .ranCommands: parts.append("Ran commands")
        case .agentActivity: parts.append("Agent activity")
        case .exploredCodebase: parts.append("Explored codebase")
        case .toolActivity: parts.append("Tool activity")
        case .none: parts.append(summary.toolCount == 1 ? "Update" : "Updates")
        }
        // Narration from conclusion
        if let narration = summary.compactConclusionText ?? summary.conclusionText {
            let trimmed = narration.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                parts.append(AgentTranscriptSummaryTextFormatter.wordBoundaryTruncate(trimmed, maxLength: 150))
            }
        }
        // Tool names only (no counts, no paths)
        if !summary.notableToolNames.isEmpty {
            parts.append(summary.notableToolNames.prefix(4).joined(separator: ", "))
        }
        return parts.joined(separator: " • ")
    }

    static func exportRowOrder(lhs: AgentChatItem, rhs: AgentChatItem) -> Bool {
        if lhs.sequenceIndex == rhs.sequenceIndex {
            return lhs.timestamp < rhs.timestamp
        }
        return lhs.sequenceIndex < rhs.sequenceIndex
    }

    static func groupedHistoryLocalizedExportEntries(
        for block: AgentTranscriptRenderBlock
    ) -> [HandoffExportEntry] {
        let childBlocks = block.groupedHistory?.sections
            .flatMap(\.childBlocks) ?? []
        logHandoffDebug("groupedHistoryLocalizedExportEntries childBlocks=\(childBlocks.count) childKinds=\(childBlocks.map(\.kind.rawValue).joined(separator: ","))")
        var entries: [HandoffExportEntry] = []
        for childBlock in childBlocks {
            logHandoffDebug("localized child kind=\(childBlock.kind) rows=\(childBlock.rows.count) rowKinds=\(childBlock.rows.map(\.kind.rawValue).joined(separator: ","))")
            switch childBlock.kind {
            case .standaloneAssistant:
                for row in childBlock.rows where row.kind == .assistant || row.kind == .assistantInline {
                    entries.append(HandoffExportEntry(
                        migratedItem: nil,
                        sourceRowID: nil,
                        xmlItems: [row],
                        turnID: block.turnID,
                        isToolBoundary: false
                    ))
                }
            case .standaloneTool:
                guard !childBlock.rows.allSatisfy({ AgentTranscriptToolVisibilityPolicy.shouldSuppressRow($0) }) else { break }
                if let toolPreviewItem = groupedHistoryToolPreviewItem(for: childBlock) {
                    entries.append(HandoffExportEntry(
                        migratedItem: nil,
                        sourceRowID: nil,
                        xmlItems: [toolPreviewItem],
                        turnID: block.turnID,
                        isToolBoundary: true
                    ))
                }
            case .standaloneNote:
                for localizedNote in groupedHistoryLocalizedNoteItems(from: childBlock.rows) {
                    entries.append(HandoffExportEntry(
                        migratedItem: nil,
                        sourceRowID: nil,
                        xmlItems: [localizedNote],
                        turnID: block.turnID,
                        isToolBoundary: false
                    ))
                }
            case .request, .activityCluster, .groupedHistory, .collapsedHistoryRange, .middleSummary, .conclusion:
                break
            }
        }
        return entries
    }

    static func handoffMigratedStandaloneToolItem(
        for block: AgentTranscriptRenderBlock
    ) -> AgentChatItem? {
        let visibleRows = block.rows.filter { !AgentTranscriptToolVisibilityPolicy.shouldSuppressRow($0) }
        if let toolResultRow = visibleRows.last(where: { $0.kind == .toolResult }) {
            return AgentToolResultPersistencePolicy.sanitizeItem(toolResultRow)
        }
        return visibleRows.first(where: { $0.kind == .toolCall })
    }

    static func groupedHistoryToolPreviewItem(
        for childBlock: AgentTranscriptRenderBlock
    ) -> AgentChatItem? {
        let visibleRows = childBlock.rows.filter { !AgentTranscriptToolVisibilityPolicy.shouldSuppressRow($0) }
        let toolCallRow = visibleRows.first(where: { $0.kind == .toolCall })
        let toolResultRow = visibleRows.last(where: { $0.kind == .toolResult })
        guard let sourceRow = toolCallRow ?? toolResultRow,
              let toolName = AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(sourceRow.toolName)
        else {
            logHandoffDebug("tool preview skipped: no toolCall/toolResult row")
            return nil
        }
        let toolExecution = childBlock.rows
            .compactMap { AgentTranscriptToolNormalizer.toolExecution(for: $0) }
            .last
        if let toolExecution,
           toolExecution.status == .failed || toolExecution.status == .cancelled
        {
            logHandoffDebug("tool preview pruned tool=\(toolName) status=\(toolExecution.status.rawValue)")
            return nil
        }
        let argsJSON = localizedGroupedHistoryPreviewArgsJSON(
            from: sourceRow,
            execution: toolExecution
        )
        logHandoffDebug("tool preview emit tool=\(toolName) args=\(argsJSON ?? "nil")")
        return AgentChatItem(
            timestamp: sourceRow.timestamp,
            kind: .toolCall,
            text: "",
            toolName: toolName,
            toolArgsJSON: argsJSON,
            sequenceIndex: sourceRow.sequenceIndex,
            isStreaming: false
        )
    }

    static func groupedHistoryLocalizedNoteItems(from rows: [AgentChatItem]) -> [AgentChatItem] {
        rows.compactMap { row in
            switch row.kind {
            case .system, .error:
                return row
            case .thinking:
                let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return AgentChatItem(
                    timestamp: row.timestamp,
                    kind: .system,
                    text: "Progress • \(trimmed)",
                    sequenceIndex: row.sequenceIndex,
                    isStreaming: false
                )
            default:
                return nil
            }
        }
    }

    static func localizedGroupedHistoryPreviewArgsJSON(
        from sourceRow: AgentChatItem,
        execution: AgentTranscriptToolExecution?
    ) -> String? {
        var object = AgentTranscriptToolNormalizer.jsonObject(from: sourceRow.toolArgsJSON)
            ?? AgentTranscriptToolNormalizer.jsonObject(from: sourceRow.toolResultJSON)
            ?? [:]
        if let execution {
            if !execution.keyPaths.isEmpty, object["key_paths"] == nil {
                object["key_paths"] = Array(execution.keyPaths.prefix(4))
            }
        }
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else {
            return sourceRow.toolArgsJSON ?? sourceRow.toolResultJSON
        }
        return String(data: data, encoding: .utf8) ?? sourceRow.toolArgsJSON ?? sourceRow.toolResultJSON
    }

    static func renderableRows(for turn: AgentTranscriptTurn, includeArchivedPresentation: Bool) -> [AgentChatItem] {
        switch turn.retentionTier {
        case .full:
            fullRows(for: turn)
        case .condensed, .summary, .archived:
            AgentTranscriptProjectionBuilder.rows(for: turn, archived: turn.retentionTier == .archived)
        }
    }

    static func sealsAssistantBoundary(
        for item: AgentChatItem,
        toolExecution: AgentTranscriptToolExecution? = nil
    ) -> Bool {
        guard item.kind == .toolCall || item.kind == .toolResult else { return false }
        let normalizedToolName = AgentTranscriptToolNormalizer.normalizedToolName(item.toolName) ?? ""
        switch normalizedToolName {
        case "set_status", "share_thoughts", "ask_user", "request_user_input", "apply_edits", "apply_patch":
            return true
        case "bash":
            let status = toolExecution?.status ?? AgentTranscriptToolNormalizer.status(for: item)
            switch status {
            case .pending, .running, .warning, .failed, .cancelled:
                return true
            case .success, .unknown:
                return false
            }
        default:
            return false
        }
    }
}
