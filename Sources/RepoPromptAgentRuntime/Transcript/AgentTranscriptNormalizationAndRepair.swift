import CryptoKit
import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

/// Internal for tests; production code treats it as an implementation detail.
package struct CollapsibleLeafDescriptor {
    package let kind: AgentTranscriptRenderBlockKind
    package let rowCount: Int
    package let containsProgressNote: Bool
    package let isReply: Bool
    package let replyBucket: Int
    package let toolSlot: Int?
    package let activityID: UUID?

    package init(
        kind: AgentTranscriptRenderBlockKind,
        rowCount: Int,
        containsProgressNote: Bool = false,
        isReply: Bool = false,
        replyBucket: Int = 0,
        toolSlot: Int? = nil,
        activityID: UUID? = nil
    ) {
        self.kind = kind
        self.rowCount = rowCount
        self.containsProgressNote = containsProgressNote
        self.isReply = isReply
        self.replyBucket = replyBucket
        self.toolSlot = toolSlot
        self.activityID = activityID
    }
}

package enum AgentTranscriptToolNormalizer {
    package static func stableExecutionID(for item: AgentChatItem) -> String {
        if let invocationID = item.toolInvocationID {
            return invocationID.uuidString.lowercased()
        }
        let toolName = normalizedToolName(item.toolName) ?? ""
        let signature = [toolName, item.toolArgsJSON ?? item.toolResultJSON ?? "", String(item.sequenceIndex)].joined(separator: "|")
        let digest = SHA256.hash(data: Data(signature.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    package static func normalizedToolName(_ raw: String?, context: AgentToolResultProcessingContext? = nil) -> String? {
        if let context { return context.normalizedToolName(raw) }
        return AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(raw)
    }

    package static func toolExecution(for item: AgentChatItem) -> AgentTranscriptToolExecution? {
        toolExecution(for: item, context: nil)
    }

    package static func toolExecution(
        for item: AgentChatItem,
        context: AgentToolResultProcessingContext?
    ) -> AgentTranscriptToolExecution? {
        if let context {
            switch context.lookupToolExecution(for: item.id) {
            case let .hit(execution):
                return execution
            case .miss:
                break
            }
        }
        guard item.kind == .toolCall || item.kind == .toolResult else {
            context?.markMissingToolExecution(for: item.id)
            return nil
        }
        let normalizedToolName = AgentTranscriptToolNormalizer.normalizedToolName(item.toolName, context: context) ?? ""
        let argsObject = jsonObject(from: item.toolArgsJSON, context: context)
        let resultObject = item.kind == .toolResult && normalizedToolName != "bash"
            ? jsonObject(from: item.toolResultJSON, context: context)
            : nil
        let status = status(for: item, resultObject: resultObject, context: context)
        let bashMetadata = normalizedToolName == "bash"
            ? BashToolResultParser.parseMetadata(raw: item.toolResultJSON, context: context)
            : nil
        let summaryOnly = bashMetadata?.isSummaryOnly ?? isSummaryOnly(resultObject: resultObject)
        let processID = bashMetadata?.processID ?? AgentToolResultProcessingContext.stringValue(resultObject, keys: ["processId", "process_id"])
        let exitCode = bashMetadata?.exitCode ?? AgentToolResultProcessingContext.intValue(resultObject, keys: ["exitCode", "exit_code", "code"])
        var keyPaths = extractKeyPaths(argsObject: argsObject, resultObject: resultObject)
        let pathSignal = if let context {
            context.pathSignal(fromToolName: item.toolName)
        } else {
            AgentTranscriptToolVisibilityPolicy.pathSignal(fromPathLikeToolName: item.toolName)
        }
        if let pathSignal, !keyPaths.contains(pathSignal) {
            keyPaths.insert(pathSignal, at: 0)
        }
        let execution = AgentTranscriptToolExecution(
            stableExecutionID: stableExecutionID(for: item),
            toolName: normalizedToolName.isEmpty ? item.toolName : normalizedToolName,
            invocationID: item.toolInvocationID,
            argsJSON: item.toolArgsJSON,
            resultJSON: item.toolResultJSON,
            toolIsError: item.toolIsError,
            status: status,
            summaryOnly: summaryOnly,
            processID: processID,
            exitCode: exitCode,
            summaryText: summaryText(for: item, keyPaths: keyPaths, status: status, context: context),
            keyPaths: keyPaths
        )
        context?.storeToolExecution(execution, for: item.id)
        return execution
    }

    package static func status(for item: AgentChatItem) -> AgentTranscriptToolStatus {
        status(for: item, context: nil)
    }

    package static func status(
        for item: AgentChatItem,
        context: AgentToolResultProcessingContext?
    ) -> AgentTranscriptToolStatus {
        let normalizedToolName = normalizedToolName(item.toolName, context: context) ?? ""
        let resultObject = normalizedToolName == "bash"
            ? nil
            : jsonObject(from: item.toolResultJSON, context: context)
        return status(for: item, resultObject: resultObject, context: context)
    }

    private static func status(
        for item: AgentChatItem,
        resultObject: [String: Any]?,
        context: AgentToolResultProcessingContext? = nil
    ) -> AgentTranscriptToolStatus {
        guard item.kind == .toolCall || item.kind == .toolResult else { return .unknown }
        if item.kind == .toolCall {
            return .pending
        }
        let normalizedToolName = normalizedToolName(item.toolName, context: context) ?? ""
        if ["ask_oracle", "oracle_chat_log"].contains(normalizedToolName),
           AgentTranscriptToolStatusSemantics.isBackgroundOracleResult(resultObject), resultObject?["oracle_results"] == nil
        {
            return item.toolIsError == true ? .failed : .success
        }
        if normalizedToolName == "agent_run" || normalizedToolName == "agent_explore" {
            if let status = transcriptStatusForAgentRunStatusWord(
                AgentToolResultProcessingContext.stringValue(resultObject, keys: ["status"])
            ) {
                return status
            }
            if let toolIsError = item.toolIsError {
                return toolIsError ? .failed : .success
            }
            if let isError = AgentToolResultProcessingContext.boolValue(resultObject, keys: ["is_error", "isError"]) {
                return isError ? .failed : .success
            }
            return .unknown
        }
        if normalizedToolName == "ask_oracle" || normalizedToolName == "oracle_send" || normalizedToolName == "context_builder" {
            // A settled group can have completed lanes even when its transport reports an error.
            if normalizedToolName != "context_builder", AgentToolResultProcessingContext.stringValue(resultObject, keys: ["status"]) == "partial_failure" {
                return .warning
            }
            if item.toolIsError == true {
                let nativeStatus = AgentTranscriptToolStatusSemantics.normalizedStatusWord(AgentToolResultProcessingContext.stringValue(resultObject, keys: ["status", "result", "outcome", "state"]))
                return nativeStatus == "cancelled" ? .cancelled : .failed
            }
            if normalizedToolName == "context_builder" {
                // The existing transcript status owns the effective operation outcome,
                // even when optional lane detail cannot fit the persisted summary.
                let outerStatus = AgentTranscriptToolStatusSemantics.normalizedStatusWord(AgentToolResultProcessingContext.stringValue(resultObject, keys: ["status"]))
                if outerStatus == "success",
                   let branch = ContextBuilderFollowUpBranch.select(responseType: AgentToolResultProcessingContext.stringValue(resultObject, keys: ["response_type", "responseType"])),
                   let reply = resultObject?[branch.rawValue] as? [String: Any],
                   let count = AgentToolResultProcessingContext.intValue(reply, keys: ["oracle_count"]), count > 1
                {
                    switch AgentToolResultProcessingContext.stringValue(reply, keys: ["status"]) {
                    case "partial_failure": return .warning
                    case "failed": return .failed
                    default: break
                    }
                }
            }
        }
        if normalizedToolName == "bash" {
            let metadata = BashToolResultParser.parseMetadata(raw: item.toolResultJSON, context: context)
            let statusWord = AgentTranscriptToolStatusSemantics.normalizedBashStatusWord(
                metadata: metadata,
                rawObject: resultObject
            )
            let status = AgentTranscriptToolStatusSemantics.transcriptStatus(fromNormalizedStatusWord: statusWord)
            if status != .unknown {
                return status
            }
            if let exitCode = metadata.exitCode {
                return exitCode == 0 ? .success : .failed
            }
        }
        if let object = resultObject {
            if let rawStatus = AgentTranscriptToolStatusSemantics.normalizedStatusWord(
                AgentToolResultProcessingContext.stringValue(object, keys: ["status", "result", "outcome", "state"])
            ) {
                let status = AgentTranscriptToolStatusSemantics.transcriptStatus(fromNormalizedStatusWord: rawStatus)
                if status != .unknown {
                    return status
                }
            }
            if let isError = AgentToolResultProcessingContext.boolValue(object, keys: ["is_error", "isError"]) {
                return isError ? .failed : .success
            }
            if let exitCode = AgentToolResultProcessingContext.intValue(object, keys: ["exitCode", "exit_code", "code"]) {
                return exitCode == 0 ? .success : .failed
            }
        }
        if let toolIsError = item.toolIsError {
            return toolIsError ? .failed : .success
        }
        return .unknown
    }

    package static func isSummaryOnly(raw: String?) -> Bool {
        isSummaryOnly(raw: raw, context: nil)
    }

    package static func isSummaryOnly(raw: String?, context: AgentToolResultProcessingContext?) -> Bool {
        BashToolResultParser.parseMetadata(raw: raw, context: context).isSummaryOnly || isSummaryOnly(resultObject: jsonObject(from: raw, context: context))
    }

    private static func isSummaryOnly(resultObject: [String: Any]?) -> Bool {
        AgentToolResultProcessingContext.boolValue(resultObject, keys: ["summary_only", "summaryOnly"]) ?? false
    }

    private static func summaryText(for item: AgentChatItem, keyPaths: [String], status: AgentTranscriptToolStatus, context: AgentToolResultProcessingContext?) -> String? {
        if !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           item.kind != .toolResult
        {
            return item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let toolName = normalizedToolName(item.toolName, context: context) ?? item.toolName ?? "tool"
        let pathSummary = keyPaths.prefix(3).joined(separator: ", ")
        if !pathSummary.isEmpty {
            return "\(toolName) • \(status.rawValue) • \(pathSummary)"
        }
        return "\(toolName) • \(status.rawValue)"
    }

    private static func extractKeyPaths(
        argsObject: [String: Any]?,
        resultObject: [String: Any]?
    ) -> [String] {
        let object = argsObject ?? resultObject
        guard let object, !object.isEmpty else { return [] }
        var collected: [String] = []
        for key in ["path", "file_path", "filePath", "new_path", "newPath"] {
            if let value = AgentToolResultProcessingContext.stringValue(object, keys: [key]), !value.isEmpty {
                collected.append(value)
            }
        }
        if let paths = object["paths"] as? [String] {
            collected.append(contentsOf: paths.filter { !$0.isEmpty })
        }
        return Array(NSOrderedSet(array: collected)) as? [String] ?? collected
    }

    package static func jsonObject(
        from raw: String?,
        context: AgentToolResultProcessingContext? = nil
    ) -> [String: Any]? {
        if let context {
            return context.jsonObject(from: raw)
        }
        guard let normalizedRaw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalizedRaw.isEmpty,
              let data = normalizedRaw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return json
    }

    private static func transcriptStatusForAgentRunStatusWord(_ raw: String?) -> AgentTranscriptToolStatus? {
        guard let normalized = AgentTranscriptToolStatusSemantics.normalizedStatusWord(raw) else {
            return nil
        }
        switch normalized {
        case "running":
            return .running
        case "waiting_for_input":
            return .warning
        case "completed":
            return .success
        case "failed":
            return .failed
        case "cancelled":
            return .cancelled
        case "expired":
            return .warning
        default:
            return nil
        }
    }
}

func mergedToolExecutionMetadata(
    _ preferred: AgentTranscriptToolExecution,
    with fallback: AgentTranscriptToolExecution
) -> AgentTranscriptToolExecution {
    var merged = preferred
    if merged.toolName == nil {
        merged.toolName = fallback.toolName
    }
    if merged.invocationID == nil {
        merged.invocationID = fallback.invocationID
    }
    if merged.argsJSON == nil {
        merged.argsJSON = fallback.argsJSON
    }
    if merged.resultJSON == nil {
        merged.resultJSON = fallback.resultJSON
    }
    if merged.toolIsError == nil {
        merged.toolIsError = fallback.toolIsError
    }
    if merged.processID == nil {
        merged.processID = fallback.processID
    }
    if merged.exitCode == nil {
        merged.exitCode = fallback.exitCode
    }
    if merged.summaryText?.isEmpty ?? true {
        merged.summaryText = fallback.summaryText
    }
    if !fallback.keyPaths.isEmpty || !merged.keyPaths.isEmpty {
        merged.keyPaths = Array(NSOrderedSet(array: fallback.keyPaths + merged.keyPaths)) as? [String]
            ?? (fallback.keyPaths + merged.keyPaths)
    }
    merged.summaryOnly = merged.summaryOnly || fallback.summaryOnly
    return merged
}

package struct AgentTranscriptImportPolicy: Equatable {
    package var hideAlwaysHiddenTools: Bool
    package var hidePendingQuestionToolCall: Bool

    package init(
        hideAlwaysHiddenTools: Bool = true,
        hidePendingQuestionToolCall: Bool = false
    ) {
        self.hideAlwaysHiddenTools = hideAlwaysHiddenTools
        self.hidePendingQuestionToolCall = hidePendingQuestionToolCall
    }

    package static let canonical = AgentTranscriptImportPolicy()

    package static func liveSession(hidePendingQuestionToolCall: Bool) -> AgentTranscriptImportPolicy {
        AgentTranscriptImportPolicy(
            hideAlwaysHiddenTools: true,
            hidePendingQuestionToolCall: hidePendingQuestionToolCall
        )
    }
}

package enum AgentTranscriptSummaryTextFormatter {
    package static func clusterSummary(
        executions: [AgentTranscriptToolExecution], shortNarration: String?,
        semanticOverride: ClusterToolCategory.SummaryTitleSemantic? = nil,
        processingContext: AgentToolResultProcessingContext? = nil
    ) -> AgentTranscriptClusterSummary {
        let normalizedNames = executions.compactMap { execution -> String? in
            let name = AgentTranscriptToolNormalizer.normalizedToolName(execution.toolName, context: processingContext) ?? ""
            return name.isEmpty ? nil : name
        }
        let toolNames = Array(NSOrderedSet(array: normalizedNames)) as? [String] ?? normalizedNames
        let counts = normalizedNames.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        let keyPaths = Array(NSOrderedSet(array: executions.flatMap(\.keyPaths))) as? [String] ?? []
        let summary = AgentTranscriptClusterSummary(
            toolCount: executions.count, toolNames: Array(toolNames.prefix(6)), toolNameCounts: counts,
            toolGroups: ClusterToolCategory.buildGroups(toolNames: counts.isEmpty ? toolNames : Array(counts.keys.sorted()), counts: counts),
            keyPaths: Array(keyPaths.prefix(6)),
            containsRunningWork: executions.contains { $0.status == .running || $0.status == .pending },
            containsFailure: executions.contains { $0.status == .failed || $0.status == .cancelled },
            containsWarning: executions.contains { $0.status == .warning }, shortNarration: shortNarration
        )
        return AgentTranscriptClusterSummary(
            toolCount: summary.toolCount, toolNames: summary.toolNames, toolNameCounts: summary.toolNameCounts,
            toolGroups: summary.toolGroups, keyPaths: summary.keyPaths,
            containsRunningWork: summary.containsRunningWork, containsFailure: summary.containsFailure,
            containsWarning: summary.containsWarning, shortNarration: summary.shortNarration,
            collapsedDisplay: collapsedDisplay(for: summary, fallbackCount: summary.toolCount, semanticOverride: semanticOverride)
        )
    }

    package static func displayNarration(_ text: String) -> String? {
        let sanitized = text.sanitizedForDisplay
        guard !sanitized.isEmpty else { return nil }
        return sanitized.count > 120 ? String(sanitized.prefix(120)) + "…" : sanitized
    }

    /// Older compact spans can have only a cached summary, with no activities to rebuild
    /// through displayNarration. Clean the presentation copy without changing saved history.
    static func sanitizedFrozenSummary(_ summary: AgentTranscriptGroupedHistorySummary) -> AgentTranscriptGroupedHistorySummary {
        let tools = summary.toolSummary
        let dirtyGroups = tools?.toolGroups.contains { $0.label.utf8.contains(0) } == true
        guard dirtyGroups || tools?.shortNarration?.utf8.contains(0) == true ||
            needsCleaning(tools?.collapsedDisplay) || needsCleaning(summary.collapsedDisplay)
        else { return summary }

        let cleanedTools = tools.map { cluster in
            AgentTranscriptClusterSummary(
                toolCount: cluster.toolCount,
                toolNames: cluster.toolNames,
                toolNameCounts: cluster.toolNameCounts,
                toolGroups: dirtyGroups ? cluster.toolGroups.map {
                    ClusterToolGroup(icon: $0.icon, label: $0.label.sanitizedForDisplay)
                } : cluster.toolGroups,
                keyPaths: cluster.keyPaths,
                containsRunningWork: cluster.containsRunningWork,
                containsFailure: cluster.containsFailure,
                containsWarning: cluster.containsWarning,
                shortNarration: cleanedText(cluster.shortNarration),
                collapsedDisplay: cleanedDisplay(cluster.collapsedDisplay)
            )
        }
        return AgentTranscriptGroupedHistorySummary(
            hiddenToolCardCount: summary.hiddenToolCardCount,
            hiddenAssistantCount: summary.hiddenAssistantCount,
            hiddenProgressCount: summary.hiddenProgressCount,
            hiddenNoteCount: summary.hiddenNoteCount,
            toolSummary: cleanedTools,
            collapsedDisplay: cleanedDisplay(summary.collapsedDisplay)
        )
    }

    private static func needsCleaning(_ display: AgentTranscriptCollapsedSummaryDisplay?) -> Bool {
        guard let display else { return false }
        return display.title.utf8.contains(0) || display.detailText?.utf8.contains(0) == true ||
            display.narrationText?.utf8.contains(0) == true || display.toolGroupText?.utf8.contains(0) == true
    }

    private static func cleanedText(_ text: String?) -> String? {
        guard let text, text.utf8.contains(0) else { return text }
        let clean = text.sanitizedForDisplay
        return clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : clean
    }

    private static func cleanedDisplay(_ display: AgentTranscriptCollapsedSummaryDisplay?) -> AgentTranscriptCollapsedSummaryDisplay? {
        guard let display, needsCleaning(display) else { return display }
        return AgentTranscriptCollapsedSummaryDisplay(
            title: cleanedText(display.title) ?? summaryTitle(for: nil, fallbackCount: display.count ?? 0),
            count: display.count,
            detailText: cleanedText(display.detailText),
            narrationText: cleanedText(display.narrationText),
            toolGroupText: cleanedText(display.toolGroupText),
            status: display.status
        )
    }

    package static func summaryTitle(
        for summary: AgentTranscriptClusterSummary?,
        fallbackCount: Int,
        semanticOverride: ClusterToolCategory.SummaryTitleSemantic? = nil,
        fallbackTitle: String? = nil
    ) -> String {
        let fallbackTitle = fallbackTitle ?? (fallbackCount == 1 ? "Update" : "Updates")
        guard let summary else { return fallbackTitle }
        switch semanticOverride ?? ClusterToolCategory.summaryTitleSemantic(
            toolNames: summary.toolNames,
            toolNameCounts: summary.toolNameCounts,
            containsRunningWork: summary.containsRunningWork
        ) {
        case .computerUse:
            return "Computer Use · \(summary.toolCount) actions"
        case .running:
            return "Running"
        case .exploredAndEdited:
            return "Explored & edited"
        case .madeChanges:
            return "Made changes"
        case .ranCommands:
            return "Ran commands"
        case .agentActivity:
            return "Agent activity"
        case .exploredCodebase:
            return "Explored codebase"
        case .toolActivity:
            return "Tool activity"
        case .none:
            return fallbackTitle
        }
    }

    package static func groupedSummarySubtitle(summary: AgentTranscriptGroupedHistorySummary) -> String {
        var parts: [String] = []
        if summary.hiddenAssistantCount > 0 {
            parts.append("\(summary.hiddenAssistantCount) assistant")
        }
        if summary.hiddenProgressCount > 0 {
            parts.append("\(summary.hiddenProgressCount) progress")
        }
        if summary.hiddenNoteCount > 0 {
            parts.append("\(summary.hiddenNoteCount) notes")
        }
        return parts.joined(separator: " • ")
    }

    package static func collapsedDisplay(
        for summary: AgentTranscriptClusterSummary?,
        fallbackCount: Int,
        fallbackText: String? = nil,
        semanticOverride: ClusterToolCategory.SummaryTitleSemantic? = nil
    ) -> AgentTranscriptCollapsedSummaryDisplay {
        let narration = summary?.shortNarration?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolGroupText = collapsedToolGroupText(summary?.toolGroups ?? [])
        // The companion label already carries "N actions"; a second count badge would repeat it.
        let isComputerUseCluster = semanticOverride == .computerUse
        return AgentTranscriptCollapsedSummaryDisplay(
            title: summaryTitle(for: summary, fallbackCount: fallbackCount, semanticOverride: semanticOverride),
            count: isComputerUseCluster ? nil : (fallbackCount > 0 ? fallbackCount : nil),
            detailText: collapsedDetailText(
                narration: summary?.shortNarration,
                toolGroups: summary?.toolGroups ?? [],
                fallbackText: fallbackText
            ),
            narrationText: (narration?.isEmpty == false) ? narration : nil,
            toolGroupText: (toolGroupText?.isEmpty == false) ? toolGroupText : nil,
            status: collapsedStatus(for: summary)
        )
    }

    package static func collapsedDisplay(summary: AgentTranscriptGroupedHistorySummary) -> AgentTranscriptCollapsedSummaryDisplay {
        collapsedDisplay(
            for: summary.toolSummary,
            fallbackCount: summary.hiddenToolCardCount,
            fallbackText: groupedSummarySubtitle(summary: summary)
        )
    }

    /// Handoff-optimized version: title + narration + tool names only (no counts, no folder paths).
    package static func groupedHistoryHandoffText(summary: AgentTranscriptGroupedHistorySummary) -> String {
        var parts: [String] = []
        parts.append(summaryTitle(for: summary.toolSummary, fallbackCount: summary.hiddenToolCardCount))
        if let narration = summary.toolSummary?.shortNarration?.trimmingCharacters(in: .whitespacesAndNewlines),
           !narration.isEmpty
        {
            parts.append(wordBoundaryTruncate(narration, maxLength: 150))
        }
        let toolNames = handoffToolChipText(summary: summary.toolSummary)
        if !toolNames.isEmpty {
            parts.append(toolNames)
        }
        return parts.joined(separator: " • ")
    }

    /// Truncates at a word boundary instead of mid-word.
    static func wordBoundaryTruncate(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        let trimmed = text.prefix(maxLength)
        if let lastSpace = trimmed.lastIndex(of: " ") {
            return String(trimmed[..<lastSpace]) + "…"
        }
        return String(trimmed) + "…"
    }

    private static func toolNameTokens(_ summary: AgentTranscriptClusterSummary) -> [String] {
        var tokens: [String] = []
        var seenTools = Set<String>()
        let uniqueTools = summary.toolNames.filter { toolName in
            let key = toolName.lowercased()
            if seenTools.contains(key) {
                return false
            }
            seenTools.insert(key)
            return true
        }
        for toolName in uniqueTools.prefix(4) {
            let count = summary.toolNameCounts[toolName] ?? summary.toolNameCounts[toolName.lowercased()] ?? 1
            tokens.append(count > 1 ? "\(toolName) ×\(count)" : toolName)
        }
        return tokens
    }

    /// Tool names only — excludes keyPaths (folder/file names) that leak into the UI chip list.
    private static func handoffToolChipText(summary: AgentTranscriptClusterSummary?) -> String {
        guard let summary else { return "" }
        let tokens = toolNameTokens(summary)
        return tokens.joined(separator: ", ")
    }

    private static func collapsedStatus(for summary: AgentTranscriptClusterSummary?) -> AgentTranscriptCollapsedSummaryStatus {
        guard let summary else { return .neutral }
        if summary.containsFailure {
            return .failure
        }
        if summary.containsWarning {
            return .warning
        }
        if summary.containsRunningWork {
            return .running
        }
        return .neutral
    }

    private static func collapsedDetailText(
        narration: String?,
        toolGroups: [ClusterToolGroup],
        fallbackText: String?
    ) -> String? {
        let parts = [
            narration?.trimmingCharacters(in: .whitespacesAndNewlines),
            collapsedToolGroupText(toolGroups),
            fallbackText?.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        .compactMap(\.self)
        .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        return Array(parts.prefix(2)).joined(separator: " • ")
    }

    private static func collapsedToolGroupText(_ toolGroups: [ClusterToolGroup]) -> String? {
        let labels = toolGroups.map(\.label).filter { !$0.isEmpty }
        guard !labels.isEmpty else { return nil }
        return labels.joined(separator: ", ")
    }
}

package enum AgentSourceItemIDRepair {
    package struct Result: Equatable {
        package let items: [AgentChatItem]
        package let diagnostics: [DuplicateDiagnostic]

        package var didRepair: Bool {
            !diagnostics.isEmpty
        }

        package init(
            items: [AgentChatItem],
            diagnostics: [DuplicateDiagnostic]
        ) {
            self.items = items
            self.diagnostics = diagnostics
        }
    }

    package enum RepairAction: Equatable {
        case droppedExactDuplicate
        case rekeyedNonIdenticalDuplicate(newID: UUID)

        package var logValue: String {
            switch self {
            case .droppedExactDuplicate:
                "dropped_exact_duplicate"
            case .rekeyedNonIdenticalDuplicate:
                "rekeyed_non_identical_duplicate"
            }
        }

        package var newID: UUID? {
            switch self {
            case .droppedExactDuplicate:
                nil
            case let .rekeyedNonIdenticalDuplicate(newID):
                newID
            }
        }
    }

    package enum RetainedPayloadRelationship: String, Equatable {
        case neitherRetained = "neither_retained"
        case firstOnly = "first_only"
        case duplicateOnly = "duplicate_only"
        case equal
        case different
    }

    package struct ItemSummary: Equatable {
        package let kind: AgentChatItemKind
        package let sequenceIndex: Int
        package let toolName: String?
        package let invocationID: UUID?
        package let summaryOnly: Bool?
        package let preservesRawPayload: Bool?
        package let retainsEphemeralRawPayload: Bool
        package let rawPayloadByteCount: Int
        package let persistedPayloadByteCount: Int?

        package var logValue: String {
            let toolValue = toolName ?? "nil"
            let invocationValue = invocationID?.uuidString ?? "nil"
            let summaryOnlyValue = summaryOnly.map { String($0) } ?? "nil"
            let preservesRawPayloadValue = preservesRawPayload.map { String($0) } ?? "nil"
            let persistedPayloadByteCountValue = persistedPayloadByteCount.map { String($0) } ?? "nil"
            return [
                "kind=\(kind.rawValue)",
                "sequence_index=\(sequenceIndex)",
                "tool=\(toolValue)",
                "invocation=\(invocationValue)",
                "summary_only=\(summaryOnlyValue)",
                "preserves_raw=\(preservesRawPayloadValue)",
                "retains_raw=\(retainsEphemeralRawPayload)",
                "raw_bytes=\(rawPayloadByteCount)",
                "persisted_bytes=\(persistedPayloadByteCountValue)"
            ].joined(separator: ",")
        }

        package init(
            kind: AgentChatItemKind,
            sequenceIndex: Int,
            toolName: String?,
            invocationID: UUID?,
            summaryOnly: Bool?,
            preservesRawPayload: Bool?,
            retainsEphemeralRawPayload: Bool,
            rawPayloadByteCount: Int,
            persistedPayloadByteCount: Int?
        ) {
            self.kind = kind
            self.sequenceIndex = sequenceIndex
            self.toolName = toolName
            self.invocationID = invocationID
            self.summaryOnly = summaryOnly
            self.preservesRawPayload = preservesRawPayload
            self.retainsEphemeralRawPayload = retainsEphemeralRawPayload
            self.rawPayloadByteCount = rawPayloadByteCount
            self.persistedPayloadByteCount = persistedPayloadByteCount
        }
    }

    package struct DuplicateDiagnostic: Equatable {
        package let duplicateID: UUID
        package let firstIndex: Int
        package let duplicateIndex: Int
        package let action: RepairAction
        package let firstSummary: ItemSummary
        package let duplicateSummary: ItemSummary
        package let retainedPayloadRelationship: RetainedPayloadRelationship

        package init(
            duplicateID: UUID,
            firstIndex: Int,
            duplicateIndex: Int,
            action: RepairAction,
            firstSummary: ItemSummary,
            duplicateSummary: ItemSummary,
            retainedPayloadRelationship: RetainedPayloadRelationship
        ) {
            self.duplicateID = duplicateID
            self.firstIndex = firstIndex
            self.duplicateIndex = duplicateIndex
            self.action = action
            self.firstSummary = firstSummary
            self.duplicateSummary = duplicateSummary
            self.retainedPayloadRelationship = retainedPayloadRelationship
        }
    }

    private static let logger = Logger(
        subsystem: "com.repoprompt.agents",
        category: "AgentModeSourceItemIntegrity"
    )

    package static func repairDuplicateIDs(
        in items: [AgentChatItem],
        context: AgentToolResultProcessingContext? = nil
    ) -> Result {
        guard !items.isEmpty else { return Result(items: items, diagnostics: []) }
        var acceptedItems: [AgentChatItem] = []
        acceptedItems.reserveCapacity(items.count)
        var firstItemByID: [UUID: (index: Int, item: AgentChatItem)] = [:]
        let originalIDs = Set(items.map(\.id))
        var reservedIDs = originalIDs
        var diagnostics: [DuplicateDiagnostic] = []

        for (index, item) in items.enumerated() {
            guard let first = firstItemByID[item.id] else {
                firstItemByID[item.id] = (index, item)
                acceptedItems.append(item)
                continue
            }

            if item == first.item {
                diagnostics.append(makeDiagnostic(
                    duplicateID: item.id,
                    firstIndex: first.index,
                    duplicateIndex: index,
                    action: .droppedExactDuplicate,
                    firstItem: first.item,
                    duplicateItem: item,
                    context: context
                ))
                continue
            }

            let newID = uniqueReplacementID(reservedIDs: &reservedIDs)
            let repairedItem = item.replacingID(newID)
            firstItemByID[newID] = (index, repairedItem)
            acceptedItems.append(repairedItem)
            diagnostics.append(makeDiagnostic(
                duplicateID: item.id,
                firstIndex: first.index,
                duplicateIndex: index,
                action: .rekeyedNonIdenticalDuplicate(newID: newID),
                firstItem: first.item,
                duplicateItem: item,
                context: context
            ))
        }

        return Result(items: acceptedItems, diagnostics: diagnostics)
    }

    package static func logDiagnostics(_ diagnostics: [DuplicateDiagnostic], context: String?) {
        let contextValue = context ?? "unknown"
        for diagnostic in diagnostics {
            let newIDValue = diagnostic.action.newID?.uuidString ?? "nil"
            logger.error(
                "Agent source item duplicate ID repaired context=\(contextValue, privacy: .public) duplicate_id=\(diagnostic.duplicateID.uuidString, privacy: .public) first_index=\(diagnostic.firstIndex, privacy: .public) duplicate_index=\(diagnostic.duplicateIndex, privacy: .public) action=\(diagnostic.action.logValue, privacy: .public) new_id=\(newIDValue, privacy: .public) retained_payload=\(diagnostic.retainedPayloadRelationship.rawValue, privacy: .public) first=\(diagnostic.firstSummary.logValue, privacy: .public) duplicate=\(diagnostic.duplicateSummary.logValue, privacy: .public)"
            )
        }
    }

    package static func logDuplicateRetainedToolResultPayload(
        duplicateID: UUID,
        firstIndex: Int,
        duplicateIndex: Int,
        firstItem: AgentChatItem,
        duplicateItem: AgentChatItem,
        firstPayload: String,
        duplicatePayload: String,
        context: String?,
        toolResultContext: AgentToolResultProcessingContext? = nil
    ) {
        let contextValue = context ?? "unknown"
        let firstSummary = itemSummary(for: firstItem, context: toolResultContext)
        let duplicateSummary = itemSummary(for: duplicateItem, context: toolResultContext)
        logger.error(
            "Duplicate retained tool-result payload item ID ignored context=\(contextValue, privacy: .public) duplicate_id=\(duplicateID.uuidString, privacy: .public) first_index=\(firstIndex, privacy: .public) duplicate_index=\(duplicateIndex, privacy: .public) payload_equal=\(firstPayload == duplicatePayload, privacy: .public) first_payload_bytes=\(firstPayload.utf8.count, privacy: .public) duplicate_payload_bytes=\(duplicatePayload.utf8.count, privacy: .public) first=\(firstSummary.logValue, privacy: .public) duplicate=\(duplicateSummary.logValue, privacy: .public)"
        )
    }

    private static func makeDiagnostic(
        duplicateID: UUID,
        firstIndex: Int,
        duplicateIndex: Int,
        action: RepairAction,
        firstItem: AgentChatItem,
        duplicateItem: AgentChatItem,
        context: AgentToolResultProcessingContext?
    ) -> DuplicateDiagnostic {
        DuplicateDiagnostic(
            duplicateID: duplicateID,
            firstIndex: firstIndex,
            duplicateIndex: duplicateIndex,
            action: action,
            firstSummary: itemSummary(for: firstItem, context: context),
            duplicateSummary: itemSummary(for: duplicateItem, context: context),
            retainedPayloadRelationship: retainedPayloadRelationship(firstItem: firstItem, duplicateItem: duplicateItem, context: context)
        )
    }

    private static func itemSummary(
        for item: AgentChatItem,
        context: AgentToolResultProcessingContext?
    ) -> ItemSummary {
        let inspection = AgentToolResultPersistencePolicy.inspectRetention(for: item, context: context)
        return ItemSummary(
            kind: item.kind,
            sequenceIndex: item.sequenceIndex,
            toolName: item.toolName,
            invocationID: item.toolInvocationID,
            summaryOnly: inspection.summaryOnly,
            preservesRawPayload: inspection.preservesRawPayload,
            retainsEphemeralRawPayload: inspection.retainsEphemeralRawPayload,
            rawPayloadByteCount: inspection.rawPayloadByteCount,
            persistedPayloadByteCount: inspection.persistedPayloadByteCount
        )
    }

    private static func retainedPayloadRelationship(
        firstItem: AgentChatItem,
        duplicateItem: AgentChatItem,
        context: AgentToolResultProcessingContext?
    ) -> RetainedPayloadRelationship {
        let firstPayload = AgentToolResultPersistencePolicy.inspectRetention(for: firstItem, context: context).retainedPayload
        let duplicatePayload = AgentToolResultPersistencePolicy.inspectRetention(for: duplicateItem, context: context).retainedPayload
        switch (firstPayload, duplicatePayload) {
        case (nil, nil):
            return .neitherRetained
        case (.some, nil):
            return .firstOnly
        case (nil, .some):
            return .duplicateOnly
        case let (.some(firstPayload), .some(duplicatePayload)):
            return firstPayload == duplicatePayload ? .equal : .different
        }
    }

    private static func uniqueReplacementID(reservedIDs: inout Set<UUID>) -> UUID {
        var candidate = UUID()
        while reservedIDs.contains(candidate) {
            candidate = UUID()
        }
        reservedIDs.insert(candidate)
        return candidate
    }
}
