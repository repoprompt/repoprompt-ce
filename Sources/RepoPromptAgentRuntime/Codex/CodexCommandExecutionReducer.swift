import Foundation
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation

/// Pure, nonisolated command-execution parsing, PID canonicalization, output merging,
/// and status classification helpers for Codex native tool execution. Safe to call off the main actor.
package enum CodexCommandExecutionReducer {
    package static let maxMergedCommandRunningOutputCharacters = 24000

    package static func normalizedExternalToolName(_ raw: String?) -> String? {
        guard let acceptedName = AgentToolNamePolicy.accepted(raw) else { return nil }
        let raw = acceptedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let lowered = raw.lowercased()
        if let webCanonical = AgentWebToolCanonicalNames.canonicalToolCardName(lowered) {
            return webCanonical
        }
        let suffix = lowered.split(separator: ".").last.map(String.init) ?? lowered
        switch suffix {
        case "local_shell", "shell", "unified_exec", "exec_command", "run_shell_command":
            return "bash"
        default:
            return AgentWebToolCanonicalNames.canonicalToolCardName(suffix) ?? suffix
        }
    }

    package static func canonicalNativeToolFallbackSignature(
        toolName: String,
        argsJSON: String?
    ) -> String {
        let normalizedToolName = normalizedExternalToolName(toolName) ?? toolName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let canonicalArgs: String = {
            guard let trimmedArgs = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmedArgs.isEmpty
            else {
                return ""
            }
            guard let data = trimmedArgs.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let pretty = JSONDictionaryHelpers.prettyJSONString(from: object, sortedKeys: true)
            else {
                return trimmedArgs
            }
            return pretty.trimmingCharacters(in: .whitespacesAndNewlines)
        }()
        return normalizedToolName + "\n" + canonicalArgs
    }

    package static func initialRunningCommandExecutionJSON(argsJSON: String?) -> String {
        var payload: [String: Any] = [
            "type": "commandExecution",
            "status": "running"
        ]
        if let command = extractCommandFromArgsJSON(argsJSON) {
            payload["command"] = command
        }
        if let processID = extractProcessIDFromArgsJSON(argsJSON) {
            payload["processId"] = processID
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return #"{"type":"commandExecution","status":"running"}"#
    }

    package static func extractCommandFromArgsJSON(_ argsJSON: String?) -> String? {
        guard let argsJSON = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines), !argsJSON.isEmpty else {
            return nil
        }
        if let data = argsJSON.data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(with: data, options: []),
           let command = extractCommandValue(from: value)
        {
            return command
        }
        return argsJSON
    }

    package static func extractCommandValue(from value: Any) -> String? {
        if let object = value as? [String: Any] {
            for key in ["command", "cmd", "input", "text", "value", "argv", "args"] {
                if let command = extractCommandValue(from: object[key] as Any) {
                    return command
                }
            }
            if let invocation = object["invocation"],
               let command = extractCommandValue(from: invocation)
            {
                return command
            }
            if let arguments = object["arguments"],
               let command = extractCommandValue(from: arguments)
            {
                return command
            }
            for nested in object.values {
                if let command = extractCommandValue(from: nested) {
                    return command
                }
            }
            return nil
        }
        if let array = value as? [Any] {
            if let joined = AgentToolResultProcessingContext.joinedStringArrayValue(from: array) {
                return joined
            }
            for nested in array {
                if let command = extractCommandValue(from: nested) {
                    return command
                }
            }
            return nil
        }
        return AgentToolResultProcessingContext.scalarCommandText(from: value, parseNested: extractCommandValue(from:))
    }

    package static func extractProcessIDFromArgsJSON(_ argsJSON: String?) -> String? {
        guard let argsJSON = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines), !argsJSON.isEmpty else {
            return nil
        }
        guard let data = argsJSON.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return nil
        }
        for key in ["processId", "process_id"] {
            if let value = object[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
            if let value = object[key] as? NSNumber {
                let text = value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    return text
                }
            }
        }
        return nil
    }

    package static func bashExecutionKey(
        invocationID: UUID?,
        fallbackSignature: String?,
        processID: String? = nil
    ) -> String? {
        if let invocationID {
            return "invocation:\(invocationID.uuidString)"
        }
        if let processID = canonicalProcessIDSet(processID).min(by: { $0.count < $1.count }) {
            return "process:\(processID)"
        }
        if let fallbackSignature = fallbackSignature?.trimmingCharacters(in: .whitespacesAndNewlines), !fallbackSignature.isEmpty {
            return "signature:\(fallbackSignature)"
        }
        return nil
    }

    package static func canonicalProcessIDSet(_ raw: String?) -> Set<String> {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return []
        }
        var values: Set<String> = [raw]
        if raw.hasPrefix("session:") {
            let stripped = String(raw.dropFirst("session:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                values.insert(stripped)
            }
        } else {
            values.insert("session:\(raw)")
        }
        return values
    }

    package static func processIDsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        let lhsSet = canonicalProcessIDSet(lhs)
        guard !lhsSet.isEmpty else { return false }
        let rhsSet = canonicalProcessIDSet(rhs)
        guard !rhsSet.isEmpty else { return false }
        return !lhsSet.isDisjoint(with: rhsSet)
    }

    /// Process identifiers and repeated commands are reusable. Neither can override an
    /// explicit invocation ID, but older events may omit an ID on one side.
    package static func compatibleBashInvocation(_ requested: UUID?, _ candidate: UUID?) -> Bool {
        guard let requested, let candidate else { return true }
        return requested == candidate
    }

    package static func isTerminalBashTranscriptItem(
        _ item: AgentChatItem,
        metadata: BashToolResultParser.Metadata
    ) -> Bool {
        guard item.kind == .toolResult else { return false }
        guard !metadata.isRunning else { return false }
        if item.toolIsError != nil {
            return true
        }
        if metadata.exitCode != nil {
            return true
        }
        return AgentTranscriptToolStatusSemantics.isTerminalStatusWord(metadata.statusWord)
    }

    package static func shouldRetainLateRunningOutputForTerminalBashResult(
        _ item: AgentChatItem,
        metadata: BashToolResultParser.Metadata
    ) -> Bool {
        if item.toolIsError == true {
            return true
        }
        if let exitCode = metadata.exitCode, exitCode != 0 {
            return true
        }
        let normalizedStatus = AgentTranscriptToolStatusSemantics.normalizedStatusWord(metadata.statusWord)
        return normalizedStatus == "failed" || normalizedStatus == "cancelled"
    }

    package static func commandExecutionTerminalResultJSONByMergingLateOutput(
        raw: String?,
        appendedOutput: String?,
        maxCharacters: Int = maxMergedCommandRunningOutputCharacters
    ) -> String? {
        guard let incomingOutput = appendedOutput,
              !incomingOutput.isEmpty,
              let raw,
              let data = raw.data(using: .utf8),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let existingOutput = commandExecutionOutputText(from: object)
        guard let mergedOutput = mergeCommandRunningOutput(
            existing: existingOutput,
            incoming: incomingOutput,
            maxCharacters: maxCharacters
        ),
            mergedOutput != existingOutput
        else { return nil }
        object["aggregatedOutput"] = mergedOutput
        object.removeValue(forKey: "aggregated_output")
        guard JSONSerialization.isValidJSONObject(object),
              let encoded = try? JSONSerialization.data(withJSONObject: object, options: []),
              let json = String(data: encoded, encoding: .utf8)
        else { return nil }
        return json
    }

    package static func commandExecutionOutputText(from object: [String: Any]) -> String? {
        for key in [
            "aggregatedOutput", "aggregated_output",
            "formattedOutput", "formatted_output",
            "recentOutput", "recent_output",
            "combinedOutput", "combined_output",
            "output", "stdout", "stderr", "text", "message", "content", "result", "log", "logs"
        ] {
            if let value = object[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return value
            }
        }
        return nil
    }

    package static func parsedBashLivenessResult(
        metadata: BashToolResultParser.Metadata,
        argsJSON: String?
    ) -> BashToolResultParser.ParsedResult {
        BashToolResultParser.ParsedResult(
            isRunning: metadata.isRunning,
            command: extractCommandFromArgsJSON(argsJSON),
            statusWord: metadata.statusWord,
            exitCode: metadata.exitCode,
            output: nil,
            processID: metadata.processID,
            isSummaryOnly: metadata.isSummaryOnly
        )
    }

    package static func commandRunningUpdateKey(
        _ update: CodexNativeSessionController.CommandExecutionRunningUpdate
    ) -> String {
        bashExecutionKey(invocationID: nil, fallbackSignature: nil, processID: update.processID)
            ?? bashExecutionKey(invocationID: update.invocationID, fallbackSignature: nil)
            ?? "unknown"
    }

    package static func mergeCommandRunningOutput(
        existing: String?,
        incoming: String?,
        maxCharacters: Int = maxMergedCommandRunningOutputCharacters
    ) -> String? {
        let existingValue = (existing?.isEmpty == false) ? existing : nil
        let incomingValue = (incoming?.isEmpty == false) ? incoming : nil
        switch (existingValue, incomingValue) {
        case (nil, nil):
            return nil
        case (let value?, nil), (nil, let value?):
            return capMergedCommandRunningOutput(value, maxCharacters: maxCharacters)
        case let (existingValue?, incomingValue?):
            let existingTail = capMergedCommandRunningOutput(existingValue, maxCharacters: maxCharacters)
            let incomingTail = capMergedCommandRunningOutput(incomingValue, maxCharacters: maxCharacters)
            let merged = existingTail + incomingTail
            return capMergedCommandRunningOutput(merged, maxCharacters: maxCharacters)
        }
    }

    package static func capMergedCommandRunningOutput(
        _ raw: String,
        maxCharacters: Int = maxMergedCommandRunningOutputCharacters
    ) -> String {
        guard raw.count > maxCharacters else { return raw }
        return String(raw.suffix(maxCharacters))
    }

    package static func mergeCommandRunningUpdates(
        _ existing: CodexNativeSessionController.CommandExecutionRunningUpdate,
        with incoming: CodexNativeSessionController.CommandExecutionRunningUpdate,
        maxCharacters: Int = maxMergedCommandRunningOutputCharacters
    ) -> CodexNativeSessionController.CommandExecutionRunningUpdate {
        let invocationID = incoming.invocationID ?? existing.invocationID
        let processID = incoming.processID ?? existing.processID
        let appendedOutput = mergeCommandRunningOutput(
            existing: existing.appendedOutput,
            incoming: incoming.appendedOutput,
            maxCharacters: maxCharacters
        )
        return .init(
            invocationID: invocationID,
            processID: processID,
            appendedOutput: appendedOutput,
            sealsAssistantBoundary: existing.sealsAssistantBoundary || incoming.sealsAssistantBoundary
        )
    }
}

package extension AgentTabSession {
    func existingBashExecutionLookup(
        invocationID: UUID?,
        processID: String?,
        fallbackSignature: String?
    ) -> (key: String, state: AgentBashLiveExecutionState)? {
        if let invocationID,
           let key = CodexCommandExecutionReducer.bashExecutionKey(invocationID: invocationID, fallbackSignature: nil),
           let state = bashLiveExecutionByKey[key]
        {
            return (key, state)
        }
        if let processID {
            let matches = bashLiveExecutionByKey.filter {
                CodexCommandExecutionReducer.compatibleBashInvocation(invocationID, $0.value.invocationID)
                    && CodexCommandExecutionReducer.processIDsMatch($0.value.processID, processID)
            }
            if matches.count == 1, let match = matches.first {
                return (match.key, match.value)
            }
            if matches.count > 1 {
                // Reused PID with no invocation ID. Follow the newest transcript anchor,
                // just as the terminal output lookup does, independent of dictionary order.
                for item in items.reversed() {
                    if let key = bashLiveExecutionKeyByTranscriptItemID[item.id], let state = matches[key] {
                        return (key, state)
                    }
                }
                return nil
            }
        }
        if let fallbackSignature,
           let key = CodexCommandExecutionReducer.bashExecutionKey(invocationID: nil, fallbackSignature: fallbackSignature),
           let state = bashLiveExecutionByKey[key],
           CodexCommandExecutionReducer.compatibleBashInvocation(invocationID, state.invocationID),
           processID == nil || state.processID == nil || CodexCommandExecutionReducer.processIDsMatch(state.processID, processID)
        {
            return (key, state)
        }
        return nil
    }

    func bashTranscriptItemIndex(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?
    ) -> Int? {
        if let invocationID {
            let indexedCandidates = indexedToolItemIndices(invocationID: invocationID)
            if let indexedMatch = indexedCandidates.last(where: {
                CodexCommandExecutionReducer.normalizedExternalToolName(items[$0].toolName) == "bash"
            }) {
                return indexedMatch
            }
            if let index = items.lastIndex(where: {
                $0.toolInvocationID == invocationID
                    && CodexCommandExecutionReducer.normalizedExternalToolName($0.toolName) == "bash"
            }) {
                return index
            }
        }
        let normalizedProcessID = processID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedProcessID, !normalizedProcessID.isEmpty {
            return items.lastIndex(where: { item in
                guard CodexCommandExecutionReducer.compatibleBashInvocation(invocationID, item.toolInvocationID),
                      CodexCommandExecutionReducer.normalizedExternalToolName(item.toolName) == "bash" else { return false }
                let livePID = bashLiveExecutionKeyByTranscriptItemID[item.id]
                    .flatMap { bashLiveExecutionByKey[$0]?.processID }
                let pid = livePID ?? BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON).processID
                return CodexCommandExecutionReducer.processIDsMatch(pid, normalizedProcessID)
            })
        }
        let fallbackSignature = CodexCommandExecutionReducer.canonicalNativeToolFallbackSignature(
            toolName: toolName,
            argsJSON: argsJSON
        )
        if let argsMatchedIndex = items.lastIndex(where: { item in
            guard CodexCommandExecutionReducer.compatibleBashInvocation(invocationID, item.toolInvocationID),
                  CodexCommandExecutionReducer.normalizedExternalToolName(item.toolName) == "bash" else { return false }
            return CodexCommandExecutionReducer.canonicalNativeToolFallbackSignature(
                toolName: item.toolName ?? toolName,
                argsJSON: item.toolArgsJSON
            ) == fallbackSignature
        }) {
            return argsMatchedIndex
        }
        return nil
    }

    func shouldApplyCommandExecutionRunningUpdateToInactiveSession(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate
    ) -> Bool {
        guard selectedAgent == .codexExec else { return false }
        if existingBashExecutionLookup(
            invocationID: runningUpdate.invocationID,
            processID: runningUpdate.processID,
            fallbackSignature: nil
        ) != nil {
            return true
        }
        guard let index = bashTranscriptItemIndex(
            toolName: "bash",
            invocationID: runningUpdate.invocationID,
            argsJSON: nil,
            processID: runningUpdate.processID
        ) else {
            return false
        }
        let item = items[index]
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
        if metadata.isRunning {
            return true
        }
        return CodexCommandExecutionReducer.isTerminalBashTranscriptItem(item, metadata: metadata)
    }

    func applyLateRunningOutputToTerminalBashResultIfNeeded(
        toolName: String = "bash",
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?,
        appendedOutput: String?
    ) -> CodexLiveBashRunningApplyResult? {
        guard let index = bashTranscriptItemIndex(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: processID
        ) else { return nil }
        let item = items[index]
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
        guard CodexCommandExecutionReducer.isTerminalBashTranscriptItem(item, metadata: metadata) else { return nil }
        guard CodexCommandExecutionReducer.shouldRetainLateRunningOutputForTerminalBashResult(item, metadata: metadata),
              let mergedJSON = CodexCommandExecutionReducer.commandExecutionTerminalResultJSONByMergingLateOutput(
                  raw: item.toolResultJSON,
                  appendedOutput: appendedOutput
              ),
              mergedJSON != item.toolResultJSON
        else {
            return .noChange
        }
        var updated = item
        updated.toolResultJSON = mergedJSON
        updated.text = mergedJSON
        replaceItem(at: index, with: updated)
        return .materializedTranscript
    }

    func ensureLiveBashExecutionState(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?,
        metadata: BashToolResultParser.Metadata? = nil,
        observedAt: Date,
        createAnchorIfNeeded: Bool = true
    ) -> AgentBashLiveExecutionState? {
        if let invocationID,
           let key = CodexCommandExecutionReducer.bashExecutionKey(invocationID: invocationID, fallbackSignature: nil),
           let state = bashLiveExecutionByKey[key]
        {
            return state
        }
        let fallbackSignature = CodexCommandExecutionReducer.canonicalNativeToolFallbackSignature(
            toolName: toolName,
            argsJSON: argsJSON
        )
        let desiredKey = CodexCommandExecutionReducer.bashExecutionKey(
            invocationID: invocationID,
            fallbackSignature: fallbackSignature,
            processID: processID
        )
        if let existing = existingBashExecutionLookup(
            invocationID: invocationID,
            processID: processID,
            fallbackSignature: fallbackSignature
        ) {
            if existing.key != desiredKey, let desiredKey, let invocationID {
                let migrated = AgentBashLiveExecutionState(
                    executionKey: desiredKey,
                    transcriptItemID: existing.state.transcriptItemID,
                    toolName: existing.state.toolName,
                    invocationID: invocationID,
                    fallbackSignature: fallbackSignature,
                    processID: processID ?? existing.state.processID,
                    command: existing.state.command,
                    statusWord: existing.state.statusWord,
                    exitCode: existing.state.exitCode,
                    output: existing.state.output,
                    isSummaryOnly: existing.state.isSummaryOnly,
                    lastSignalAt: observedAt
                )
                removeBashLiveExecution(forKey: existing.key)
                setBashLiveExecution(migrated)
                if let index = items.lastIndex(where: { $0.id == migrated.transcriptItemID }),
                   items[index].toolInvocationID == nil
                {
                    mutateItem(at: index) { $0.toolInvocationID = invocationID }
                }
                return migrated
            }
            return existing.state
        }
        guard createAnchorIfNeeded else { return nil }
        var itemIndex: Int
        if let existingIndex = bashTranscriptItemIndex(
            toolName: toolName, invocationID: invocationID, argsJSON: argsJSON, processID: processID
        ), (invocationID != nil && items[existingIndex].toolInvocationID == invocationID) || !CodexCommandExecutionReducer.isTerminalBashTranscriptItem(
            items[existingIndex], metadata: BashToolResultParser.parseLivenessMetadata(raw: items[existingIndex].toolResultJSON)
        ) {
            itemIndex = existingIndex
            var item = items[itemIndex]
            var didChange = false
            if item.kind != .toolResult {
                item.kind = .toolResult
                didChange = true
            }
            if item.toolInvocationID == nil, let invocationID {
                item.toolInvocationID = invocationID
                didChange = true
            }
            if item.toolArgsJSON == nil, let argsJSON {
                item.toolArgsJSON = argsJSON
                didChange = true
            }
            if item.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                let runningJSON = CodexCommandExecutionReducer.initialRunningCommandExecutionJSON(argsJSON: argsJSON)
                item.toolResultJSON = runningJSON
                item.text = runningJSON
                didChange = true
            }
            if didChange {
                replaceItem(at: itemIndex, with: item)
            }
        } else {
            let runningJSON = CodexCommandExecutionReducer.initialRunningCommandExecutionJSON(argsJSON: argsJSON)
            let runningItem = AgentChatItem.toolResult(
                name: toolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                resultJSON: runningJSON,
                isError: false,
                sequenceIndex: nextSequenceIndex
            )
            appendItem(runningItem)
            itemIndex = items.count - 1
        }
        let item = items[itemIndex]
        let livenessMetadata = metadata ?? BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
        guard let executionKey = CodexCommandExecutionReducer.bashExecutionKey(
            invocationID: invocationID ?? item.toolInvocationID,
            fallbackSignature: fallbackSignature,
            processID: processID ?? livenessMetadata.processID
        ) else { return nil }
        if let existing = bashLiveExecutionByKey[executionKey], existing.transcriptItemID == item.id {
            return existing
        }
        let state = AgentBashLiveExecutionState(
            executionKey: executionKey,
            transcriptItemID: item.id,
            toolName: toolName,
            invocationID: invocationID ?? item.toolInvocationID,
            fallbackSignature: fallbackSignature,
            processID: processID ?? livenessMetadata.processID,
            command: CodexCommandExecutionReducer.extractCommandFromArgsJSON(argsJSON ?? item.toolArgsJSON),
            statusWord: livenessMetadata.statusWord ?? "running",
            exitCode: livenessMetadata.exitCode,
            output: nil,
            isSummaryOnly: livenessMetadata.isSummaryOnly,
            lastSignalAt: observedAt
        )
        setBashLiveExecution(state)
        return state
    }

    @discardableResult
    func upsertLiveBashExecution(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        parsedResult: BashToolResultParser.ParsedResult,
        metadata: BashToolResultParser.Metadata? = nil,
        observedAt: Date,
        createAnchorIfNeeded: Bool = true
    ) -> Bool {
        guard var state = ensureLiveBashExecutionState(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: parsedResult.processID,
            metadata: metadata,
            observedAt: observedAt,
            createAnchorIfNeeded: createAnchorIfNeeded
        ) else {
            return false
        }
        let previous = state
        state.processID = parsedResult.processID ?? state.processID
        state.command = parsedResult.command ?? state.command ?? CodexCommandExecutionReducer.extractCommandFromArgsJSON(argsJSON)
        state.statusWord = parsedResult.statusWord ?? (parsedResult.isRunning ? "running" : state.statusWord)
        state.exitCode = parsedResult.isRunning ? nil : (parsedResult.exitCode ?? state.exitCode)
        state.output = CodexCommandExecutionReducer.mergeCommandRunningOutput(existing: state.output, incoming: parsedResult.output)
        state.isSummaryOnly = parsedResult.isRunning ? parsedResult.isSummaryOnly : (state.isSummaryOnly || parsedResult.isSummaryOnly)
        state.lastSignalAt = observedAt
        guard state != previous else { return false }
        setBashLiveExecution(state)
        return true
    }

    @discardableResult
    func applyLiveBashRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        observedAt: Date,
        canMaterializeRunningOutput: Bool
    ) -> CodexLiveBashRunningApplyResult {
        let sourceItemsRevisionBefore = sourceItemsRevision
        let liveExecutionsBefore = bashLiveExecutionByKey
        let existingLookup = existingBashExecutionLookup(
            invocationID: runningUpdate.invocationID,
            processID: runningUpdate.processID,
            fallbackSignature: nil
        )
        let indexedTail = runningUpdate.invocationID.flatMap { indexedToolItemIndices(invocationID: $0).last }
        let existingItemMatch: (index: Int, item: AgentChatItem, metadata: BashToolResultParser.Metadata)? = {
            guard let anchor = existingLookup?.state.transcriptItemID else { return nil }
            let index: Int
            if let indexedTail, items[indexedTail].id == anchor {
                index = indexedTail
            } else if let previous = items.lastIndex(where: { $0.id == anchor }) {
                index = previous
            } else {
                return nil
            }
            let item = items[index]
            let metadata = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
            return (index, item, metadata)
        }()
        let shouldMaterializeToTranscript: Bool = {
            guard canMaterializeRunningOutput else { return false }
            guard let existingItemMatch else { return true }
            if existingItemMatch.item.kind != .toolResult || existingItemMatch.item.toolIsError == true {
                return true
            }
            return !existingItemMatch.metadata.isRunning
        }()
        let skipsTerminalLateOutputCheck: Bool = {
            guard let existingItemMatch,
                  !CodexCommandExecutionReducer.isTerminalBashTranscriptItem(
                      existingItemMatch.item,
                      metadata: existingItemMatch.metadata
                  ),
                  let invocationID = runningUpdate.invocationID,
                  existingItemMatch.item.toolInvocationID == invocationID,
                  indexedTail == existingItemMatch.index
            else {
                return false
            }
            return true
        }()
        if !skipsTerminalLateOutputCheck,
           let terminalApplyResult = applyLateRunningOutputToTerminalBashResultIfNeeded(
               invocationID: runningUpdate.invocationID,
               argsJSON: nil,
               processID: runningUpdate.processID,
               appendedOutput: runningUpdate.appendedOutput
           )
        {
            return terminalApplyResult
        }
        // The terminal check above already resolved the invocation, including PID fallback.
        // An ID arriving after a PID-only start must promote that anchor before reuse.
        let needsPromotion = runningUpdate.invocationID != nil && existingLookup?.state.invocationID == nil
        guard var state = (needsPromotion ? nil : existingLookup?.state) ?? ensureLiveBashExecutionState(
            toolName: "bash",
            invocationID: runningUpdate.invocationID,
            argsJSON: nil,
            processID: runningUpdate.processID,
            observedAt: observedAt
        ) else {
            return .noChange
        }
        let previous = state
        state.processID = runningUpdate.processID ?? state.processID
        state.statusWord = "running"
        state.exitCode = nil
        state.isSummaryOnly = false
        state.output = CodexCommandExecutionReducer.mergeCommandRunningOutput(
            existing: state.output,
            incoming: runningUpdate.appendedOutput
        )
        state.lastSignalAt = observedAt
        guard state != previous else {
            if sourceItemsRevision != sourceItemsRevisionBefore {
                return canMaterializeRunningOutput ? .materializedTranscript : .liveStateOnly
            }
            if bashLiveExecutionByKey != liveExecutionsBefore {
                return .liveStateOnly
            }
            return .noChange
        }
        setBashLiveExecution(state)
        if shouldMaterializeToTranscript {
            if materializeRunningBashExecution(state) {
                return .materializedTranscript
            }
        }
        if sourceItemsRevision != sourceItemsRevisionBefore {
            return canMaterializeRunningOutput ? .materializedTranscript : .liveStateOnly
        }
        return .liveStateOnly
    }

    @discardableResult
    func materializeRunningBashExecution(_ state: AgentBashLiveExecutionState) -> Bool {
        guard let index = items.lastIndex(where: { $0.id == state.transcriptItemID }) else {
            return false
        }
        var item = items[index]
        let nextJSON = state.renderedResultJSON
        let desiredIsError = item.toolIsError == true
        let shouldUpdate = item.kind != .toolResult
            || item.toolResultJSON != nextJSON
            || item.toolIsError != desiredIsError
            || item.toolInvocationID != state.invocationID
            || item.toolName != state.toolName
        guard shouldUpdate else { return false }
        item.kind = .toolResult
        item.toolName = state.toolName
        item.toolInvocationID = state.invocationID ?? item.toolInvocationID
        item.toolResultJSON = nextJSON
        item.toolIsError = desiredIsError
        item.text = nextJSON
        replaceItem(at: index, with: item)
        return true
    }

    @discardableResult
    func commitBashCompletion(
        _ liveState: AgentBashLiveExecutionState,
        invocationID: UUID?,
        argsJSON: String?,
        resultJSON: String?,
        statusWord: String,
        isError: Bool?
    ) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == liveState.transcriptItemID }) else {
            removeBashLiveExecution(forKey: liveState.executionKey)
            return false
        }
        var item = items[index]
        let baseJSON = liveState.renderedResultJSON
        let finalJSON: String = if let resultJSON, !resultJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            CodexRolloutSignals.mergeCommandExecutionCompletionPayload(
                existing: baseJSON,
                incoming: resultJSON,
                argsJSON: argsJSON ?? item.toolArgsJSON
            )
        } else {
            CodexWatchdogPolicy.withCommandExecutionTerminalStatus(raw: baseJSON, status: statusWord)
        }
        item.kind = .toolResult
        item.toolInvocationID = invocationID ?? item.toolInvocationID
        item.toolArgsJSON = argsJSON ?? item.toolArgsJSON
        item.toolResultJSON = finalJSON
        item.toolIsError = isError ?? item.toolIsError
        item.text = finalJSON
        replaceItem(at: index, with: item)
        removeBashLiveExecution(forKey: liveState.executionKey)
        return true
    }

    func rebuildLiveBashExecutionState() {
        clearBashLiveExecutions()
        for item in items {
            guard item.kind == .toolResult else { continue }
            guard CodexCommandExecutionReducer.normalizedExternalToolName(item.toolName) == "bash" else { continue }
            let metadata = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
            if metadata.isRunning {
                _ = upsertLiveBashExecution(
                    toolName: item.toolName ?? "bash",
                    invocationID: item.toolInvocationID,
                    argsJSON: item.toolArgsJSON,
                    parsedResult: CodexCommandExecutionReducer.parsedBashLivenessResult(
                        metadata: metadata,
                        argsJSON: item.toolArgsJSON
                    ),
                    metadata: metadata,
                    observedAt: item.timestamp
                )
            }
        }
    }
}
