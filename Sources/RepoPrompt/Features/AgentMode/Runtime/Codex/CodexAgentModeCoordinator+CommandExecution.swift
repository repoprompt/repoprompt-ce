import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
#if canImport(Darwin)
    import Darwin
#endif

@MainActor
extension CodexAgentModeCoordinator {
    static func normalizedExternalToolName(_ raw: String?) -> String? {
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

    private static func initialRunningCommandExecutionJSON(argsJSON: String?) -> String {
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

    private static func extractCommandFromArgsJSON(_ argsJSON: String?) -> String? {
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

    private static func extractCommandValue(from value: Any) -> String? {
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

    static func extractProcessIDFromArgsJSON(_ argsJSON: String?) -> String? {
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

    private static func bashExecutionKey(
        invocationID: UUID?,
        fallbackSignature: String?,
        processID: String? = nil
    ) -> String? {
        if let invocationID {
            return "invocation:\(invocationID.uuidString)"
        }
        if let fallbackSignature = fallbackSignature?.trimmingCharacters(in: .whitespacesAndNewlines), !fallbackSignature.isEmpty {
            return "signature:\(fallbackSignature)"
        }
        if let processID = processID?.trimmingCharacters(in: .whitespacesAndNewlines), !processID.isEmpty {
            return "process:\(processID)"
        }
        return nil
    }

    static func canonicalProcessIDSet(_ raw: String?) -> Set<String> {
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

    static func processIDsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        let lhsSet = canonicalProcessIDSet(lhs)
        guard !lhsSet.isEmpty else { return false }
        let rhsSet = canonicalProcessIDSet(rhs)
        guard !rhsSet.isEmpty else { return false }
        return !lhsSet.isDisjoint(with: rhsSet)
    }

    func existingBashExecutionLookup(
        invocationID: UUID?,
        processID: String?,
        fallbackSignature: String?,
        session: AgentTabSession
    ) -> (key: String, state: AgentBashLiveExecutionState)? {
        if let invocationID,
           let key = Self.bashExecutionKey(invocationID: invocationID, fallbackSignature: nil),
           let state = session.bashLiveExecutionByKey[key]
        {
            return (key, state)
        }
        if let fallbackSignature,
           let key = Self.bashExecutionKey(invocationID: nil, fallbackSignature: fallbackSignature),
           let state = session.bashLiveExecutionByKey[key]
        {
            return (key, state)
        }
        if let processID,
           let match = session.bashLiveExecutionByKey.first(where: { Self.processIDsMatch($0.value.processID, processID) })
        {
            return (match.key, match.value)
        }
        return nil
    }

    private func bashTranscriptItemIndex(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?,
        session: AgentTabSession
    ) -> Int? {
        if let invocationID,
           let index = session.items.lastIndex(where: {
               $0.toolInvocationID == invocationID && Self.normalizedExternalToolName($0.toolName) == "bash"
           })
        {
            return index
        }
        let normalizedProcessID = processID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedProcessID, !normalizedProcessID.isEmpty {
            return session.items.lastIndex(where: { item in
                guard Self.normalizedExternalToolName(item.toolName) == "bash" else { return false }
                return Self.processIDsMatch(BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON).processID, normalizedProcessID)
            })
        }
        let fallbackSignature = Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        if let argsMatchedIndex = session.items.lastIndex(where: { item in
            guard Self.normalizedExternalToolName(item.toolName) == "bash" else { return false }
            return Self.canonicalNativeToolFallbackSignature(toolName: item.toolName ?? toolName, argsJSON: item.toolArgsJSON) == fallbackSignature
        }) {
            return argsMatchedIndex
        }
        return nil
    }

    func shouldApplyCommandExecutionRunningUpdateToInactiveSession(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession
    ) -> Bool {
        guard session.selectedAgent == .codexExec else { return false }
        if existingBashExecutionLookup(
            invocationID: runningUpdate.invocationID,
            processID: runningUpdate.processID,
            fallbackSignature: nil,
            session: session
        ) != nil {
            return true
        }
        guard let index = bashTranscriptItemIndex(
            toolName: "bash",
            invocationID: runningUpdate.invocationID,
            argsJSON: nil,
            processID: runningUpdate.processID,
            session: session
        ) else {
            return false
        }
        let item = session.items[index]
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
        if metadata.isRunning {
            return true
        }
        return Self.isTerminalBashTranscriptItem(item, metadata: metadata)
    }

    func canMaterializeRunningBashOutput(for session: AgentTabSession) -> Bool {
        // An independent host owns the transcript regardless of where it is presented.
        routingOwner?.identity.kind == .independent
            || presentationRuntime.canPublishActiveTranscriptBindings(for: session)
    }

    private static func isTerminalBashTranscriptItem(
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

    private static func shouldRetainLateRunningOutputForTerminalBashResult(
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

    func applyLateRunningOutputToTerminalBashResultIfNeeded(
        toolName: String = "bash",
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?,
        appendedOutput: String?,
        session: AgentTabSession
    ) -> LiveBashRunningApplyResult? {
        guard let index = bashTranscriptItemIndex(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: processID,
            session: session
        ) else { return nil }
        let item = session.items[index]
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
        guard Self.isTerminalBashTranscriptItem(item, metadata: metadata) else { return nil }
        guard Self.shouldRetainLateRunningOutputForTerminalBashResult(item, metadata: metadata),
              let mergedJSON = Self.commandExecutionTerminalResultJSONByMergingLateOutput(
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
        session.replaceItem(at: index, with: updated)
        return .materializedTranscript
    }

    private static func commandExecutionTerminalResultJSONByMergingLateOutput(
        raw: String?,
        appendedOutput: String?
    ) -> String? {
        guard let incomingOutput = appendedOutput,
              !incomingOutput.isEmpty,
              let raw,
              let data = raw.data(using: .utf8),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let existingOutput = commandExecutionOutputText(from: object)
        guard let mergedOutput = mergeCommandRunningOutput(existing: existingOutput, incoming: incomingOutput),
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

    private static func commandExecutionOutputText(from object: [String: Any]) -> String? {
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

    func ensureLiveBashExecutionState(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        processID: String?,
        metadata: BashToolResultParser.Metadata? = nil,
        session: AgentTabSession,
        observedAt: Date,
        createAnchorIfNeeded: Bool = true
    ) -> AgentBashLiveExecutionState? {
        let fallbackSignature = Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        let desiredKey = Self.bashExecutionKey(
            invocationID: invocationID,
            fallbackSignature: fallbackSignature,
            processID: processID
        )
        if let existing = existingBashExecutionLookup(
            invocationID: invocationID,
            processID: processID,
            fallbackSignature: fallbackSignature,
            session: session
        ) {
            if existing.key != desiredKey, let desiredKey {
                let migrated = AgentBashLiveExecutionState(
                    executionKey: desiredKey,
                    transcriptItemID: existing.state.transcriptItemID,
                    toolName: existing.state.toolName,
                    invocationID: invocationID ?? existing.state.invocationID,
                    fallbackSignature: fallbackSignature,
                    processID: processID ?? existing.state.processID,
                    command: existing.state.command,
                    statusWord: existing.state.statusWord,
                    exitCode: existing.state.exitCode,
                    output: existing.state.output,
                    isSummaryOnly: existing.state.isSummaryOnly,
                    lastSignalAt: observedAt
                )
                session.removeBashLiveExecution(forKey: existing.key)
                session.setBashLiveExecution(migrated)
                return migrated
            }
            return existing.state
        }
        guard createAnchorIfNeeded else { return nil }
        var itemIndex: Int
        if let existingIndex = bashTranscriptItemIndex(toolName: toolName, invocationID: invocationID, argsJSON: argsJSON, processID: processID, session: session) {
            itemIndex = existingIndex
            var item = session.items[itemIndex]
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
                let runningJSON = Self.initialRunningCommandExecutionJSON(argsJSON: argsJSON)
                item.toolResultJSON = runningJSON
                item.text = runningJSON
                didChange = true
            }
            if didChange {
                session.replaceItem(at: itemIndex, with: item)
            }
        } else {
            let runningJSON = Self.initialRunningCommandExecutionJSON(argsJSON: argsJSON)
            let runningItem = AgentChatItem.toolResult(
                name: toolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                resultJSON: runningJSON,
                isError: false,
                sequenceIndex: session.nextSequenceIndex
            )
            session.appendItem(runningItem)
            itemIndex = session.items.count - 1
        }
        let item = session.items[itemIndex]
        let livenessMetadata = metadata ?? BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
        guard let executionKey = desiredKey ?? Self.bashExecutionKey(invocationID: item.toolInvocationID, fallbackSignature: fallbackSignature, processID: livenessMetadata.processID) else {
            return nil
        }
        let state = AgentBashLiveExecutionState(
            executionKey: executionKey,
            transcriptItemID: item.id,
            toolName: toolName,
            invocationID: invocationID ?? item.toolInvocationID,
            fallbackSignature: fallbackSignature,
            processID: processID ?? livenessMetadata.processID,
            command: Self.extractCommandFromArgsJSON(argsJSON ?? item.toolArgsJSON),
            statusWord: livenessMetadata.statusWord ?? "running",
            exitCode: livenessMetadata.exitCode,
            output: nil,
            isSummaryOnly: livenessMetadata.isSummaryOnly,
            lastSignalAt: observedAt
        )
        session.setBashLiveExecution(state)
        return state
    }

    @discardableResult
    func upsertLiveBashExecution(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        parsedResult: BashToolResultParser.ParsedResult,
        metadata: BashToolResultParser.Metadata? = nil,
        session: AgentTabSession,
        observedAt: Date,
        createAnchorIfNeeded: Bool = true
    ) -> Bool {
        guard var state = ensureLiveBashExecutionState(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: parsedResult.processID,
            metadata: metadata,
            session: session,
            observedAt: observedAt,
            createAnchorIfNeeded: createAnchorIfNeeded
        ) else {
            return false
        }
        let previous = state
        state.processID = parsedResult.processID ?? state.processID
        state.command = parsedResult.command ?? state.command ?? Self.extractCommandFromArgsJSON(argsJSON)
        state.statusWord = parsedResult.statusWord ?? (parsedResult.isRunning ? "running" : state.statusWord)
        state.exitCode = parsedResult.isRunning ? nil : (parsedResult.exitCode ?? state.exitCode)
        state.output = Self.mergeCommandRunningOutput(existing: state.output, incoming: parsedResult.output)
        state.isSummaryOnly = parsedResult.isRunning ? parsedResult.isSummaryOnly : (state.isSummaryOnly || parsedResult.isSummaryOnly)
        state.lastSignalAt = observedAt
        guard state != previous else { return false }
        session.setBashLiveExecution(state)
        return true
    }

    static func parsedBashLivenessResult(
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

    @discardableResult
    func applyLiveBashRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession,
        observedAt: Date
    ) -> LiveBashRunningApplyResult {
        let sourceItemsRevisionBefore = session.sourceItemsRevision
        let liveExecutionsBefore = session.bashLiveExecutionByKey
        let existingLookup = existingBashExecutionLookup(
            invocationID: runningUpdate.invocationID,
            processID: runningUpdate.processID,
            fallbackSignature: nil,
            session: session
        )
        let canMaterializeRunningOutput = canMaterializeRunningBashOutput(for: session)
        let shouldMaterializeToTranscript: Bool = {
            guard canMaterializeRunningOutput else { return false }
            guard let existingLookup else { return true }
            guard let item = session.items.first(where: { $0.id == existingLookup.state.transcriptItemID }) else {
                return true
            }
            if item.kind != .toolResult || item.toolIsError == true {
                return true
            }
            return !BashToolResultParser.parse(raw: item.toolResultJSON, argsJSON: item.toolArgsJSON).isRunning
        }()
        if let terminalApplyResult = applyLateRunningOutputToTerminalBashResultIfNeeded(
            invocationID: runningUpdate.invocationID,
            argsJSON: nil,
            processID: runningUpdate.processID,
            appendedOutput: runningUpdate.appendedOutput,
            session: session
        ) {
            return terminalApplyResult
        }
        if existingLookup == nil,
           let processID = runningUpdate.processID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !processID.isEmpty,
           let transcriptItem = session.items.last(where: { item in
               guard Self.normalizedExternalToolName(item.toolName) == "bash" else { return false }
               return Self.processIDsMatch(BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON).processID, processID)
           })
        {
            let parsed = BashToolResultParser.parseLivenessMetadata(raw: transcriptItem.toolResultJSON)
            if !parsed.isRunning,
               transcriptItem.toolIsError == false || parsed.exitCode == 0 || parsed.statusWord == "completed"
            {
                return .noChange
            }
        }
        guard var state = existingLookup?.state ?? ensureLiveBashExecutionState(
            toolName: "bash",
            invocationID: runningUpdate.invocationID,
            argsJSON: nil,
            processID: runningUpdate.processID,
            session: session,
            observedAt: observedAt
        ) else {
            return .noChange
        }
        let previous = state
        state.processID = runningUpdate.processID ?? state.processID
        state.statusWord = "running"
        state.exitCode = nil
        state.isSummaryOnly = false
        state.output = Self.mergeCommandRunningOutput(existing: state.output, incoming: runningUpdate.appendedOutput)
        state.lastSignalAt = observedAt
        guard state != previous else {
            if session.sourceItemsRevision != sourceItemsRevisionBefore {
                return canMaterializeRunningOutput ? .materializedTranscript : .liveStateOnly
            }
            if session.bashLiveExecutionByKey != liveExecutionsBefore {
                return .liveStateOnly
            }
            return .noChange
        }
        session.setBashLiveExecution(state)
        if shouldMaterializeToTranscript {
            if materializeRunningBashExecution(state, session: session) {
                return .materializedTranscript
            }
        }
        if session.sourceItemsRevision != sourceItemsRevisionBefore {
            return canMaterializeRunningOutput ? .materializedTranscript : .liveStateOnly
        }
        return .liveStateOnly
    }

    @discardableResult
    func materializeRunningBashExecution(
        _ state: AgentBashLiveExecutionState,
        session: AgentTabSession
    ) -> Bool {
        guard let index = session.items.firstIndex(where: { $0.id == state.transcriptItemID }) else {
            return false
        }
        var item = session.items[index]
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
        session.replaceItem(at: index, with: item)
        return true
    }

    @discardableResult
    func finalizeLiveBashExecution(
        toolName: String,
        invocationID: UUID?,
        argsJSON: String?,
        resultJSON: String?,
        statusWord: String,
        isError: Bool?,
        session: AgentTabSession,
        observedAt: Date
    ) -> Bool {
        flushPendingCommandRunningUpdatesBeforeFinalization(session: session, observedAt: observedAt)
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: resultJSON)
        let fallbackSignature = Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON)
        guard let liveState = existingBashExecutionLookup(
            invocationID: invocationID,
            processID: metadata.processID,
            fallbackSignature: fallbackSignature,
            session: session
        )?.state ?? ensureLiveBashExecutionState(
            toolName: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            processID: metadata.processID,
            session: session,
            observedAt: observedAt
        ) else {
            return false
        }
        guard let index = session.items.firstIndex(where: { $0.id == liveState.transcriptItemID }) else {
            session.removeBashLiveExecution(forKey: liveState.executionKey)
            return false
        }
        var item = session.items[index]
        let baseJSON = liveState.renderedResultJSON
        let finalJSON: String = if let resultJSON, !resultJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            CodexNativeSessionController.mergeCommandExecutionCompletionPayload(
                existing: baseJSON,
                incoming: resultJSON,
                argsJSON: argsJSON ?? item.toolArgsJSON
            )
        } else {
            Self.withCommandExecutionTerminalStatus(raw: baseJSON, status: statusWord)
        }
        item.kind = .toolResult
        item.toolInvocationID = invocationID ?? item.toolInvocationID
        item.toolArgsJSON = argsJSON ?? item.toolArgsJSON
        item.toolResultJSON = finalJSON
        item.toolIsError = isError ?? item.toolIsError
        item.text = finalJSON
        session.replaceItem(at: index, with: item)
        session.removeBashLiveExecution(forKey: liveState.executionKey)
        return true
    }

    func rebuildLiveBashExecutionState(from session: AgentTabSession) {
        session.clearBashLiveExecutions()
        for item in session.items {
            guard item.kind == .toolResult else { continue }
            guard Self.normalizedExternalToolName(item.toolName) == "bash" else { continue }
            let metadata = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
            if metadata.isRunning {
                _ = upsertLiveBashExecution(
                    toolName: item.toolName ?? "bash",
                    invocationID: item.toolInvocationID,
                    argsJSON: item.toolArgsJSON,
                    parsedResult: Self.parsedBashLivenessResult(metadata: metadata, argsJSON: item.toolArgsJSON),
                    metadata: metadata,
                    session: session,
                    observedAt: item.timestamp
                )
            }
        }
    }

    private func commandRunningUpdateKey(_ update: CodexNativeSessionController.CommandExecutionRunningUpdate) -> String {
        if let processID = update.processID, !processID.isEmpty {
            return "process:\(processID)"
        }
        if let invocationID = update.invocationID {
            return "invocation:\(invocationID.uuidString)"
        }
        return "unknown"
    }

    @discardableResult
    private func flushPendingCommandRunningUpdatesBeforeFinalization(
        session: AgentTabSession,
        observedAt: Date
    ) -> LiveBashRunningApplyResult {
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningFlushUsesLiveOutputDelay = false
        guard !session.pendingCommandRunningByKey.isEmpty else { return .noChange }
        let updates = Array(session.pendingCommandRunningByKey.values)
        session.pendingCommandRunningByKey.removeAll()
        var applyResult: LiveBashRunningApplyResult = .noChange
        for update in updates {
            applyResult.merge(applyLiveBashRunningUpdate(update, session: session, observedAt: observedAt))
            logCodex("[AgentModeVM][CodexUI] commandExecutionRunning pre-finalize invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)")
        }
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment("provider.codex.commandRunning.flushBeforeFinalize", tabID: session.tabID)
                perfRecorder.event(
                    "provider.codex.commandRunning.flushBeforeFinalize",
                    tabID: session.tabID,
                    fields: [
                        "batchSize": String(updates.count),
                        "didChange": String(applyResult.didChange)
                    ]
                )
            }
        #endif
        return applyResult
    }

    private static func mergeCommandRunningOutput(
        existing: String?,
        incoming: String?
    ) -> String? {
        let existingValue = (existing?.isEmpty == false) ? existing : nil
        let incomingValue = (incoming?.isEmpty == false) ? incoming : nil
        switch (existingValue, incomingValue) {
        case (nil, nil):
            return nil
        case (let value?, nil), (nil, let value?):
            return capMergedCommandRunningOutput(value)
        case let (existingValue?, incomingValue?):
            let existingTail = capMergedCommandRunningOutput(existingValue)
            let incomingTail = capMergedCommandRunningOutput(incomingValue)
            let merged = existingTail + incomingTail
            return capMergedCommandRunningOutput(merged)
        }
    }

    private static func capMergedCommandRunningOutput(_ raw: String) -> String {
        let maxCharacters = maxMergedCommandRunningOutputCharacters
        guard raw.count > maxCharacters else { return raw }
        return String(raw.suffix(maxCharacters))
    }

    private func mergeCommandRunningUpdates(
        _ existing: CodexNativeSessionController.CommandExecutionRunningUpdate,
        with incoming: CodexNativeSessionController.CommandExecutionRunningUpdate
    ) -> CodexNativeSessionController.CommandExecutionRunningUpdate {
        let invocationID = incoming.invocationID ?? existing.invocationID
        let processID = incoming.processID ?? existing.processID
        let appendedOutput = Self.mergeCommandRunningOutput(
            existing: existing.appendedOutput,
            incoming: incoming.appendedOutput
        )
        return .init(
            invocationID: invocationID,
            processID: processID,
            appendedOutput: appendedOutput,
            sealsAssistantBoundary: existing.sealsAssistantBoundary || incoming.sealsAssistantBoundary
        )
    }

    private func commandRunningCoalesceDelayNanos(
        for update: CodexNativeSessionController.CommandExecutionRunningUpdate
    ) -> UInt64 {
        if update.sealsAssistantBoundary {
            return commandRunningStatusCoalesceDelayNanos
        }
        let hasOutput = update.appendedOutput?.isEmpty == false
        return hasOutput ? commandRunningLiveOutputCoalesceDelayNanos : commandRunningStatusCoalesceDelayNanos
    }

    #if DEBUG
        func test_installTransportClosedFallback(_ task: Task<Void, Never>, tabID: UUID) {
            codexTransportClosedFallbackTasksByTabID.set(tabID, task: task)
        }

        @_spi(TestSupport)
        public func test_dispatchCodexFallbackHead(
            session: AgentTabSession,
            expectedQueueID: UUID,
            beginsSuccessorAttempt: Bool
        ) async -> Bool {
            await dispatchCodexFallbackHead(
                session: session,
                expectedQueueID: expectedQueueID,
                beginsSuccessorAttempt: beginsSuccessorAttempt
            )
        }

        @_spi(TestSupport)
        public func test_setWorkspaceResolutionFailurePublicationGate(
            _ gate: (@Sendable () async -> Void)?
        ) {
            testWorkspaceResolutionFailurePublicationGate = gate
        }

        @_spi(TestSupport)
        public func test_gateFirstTurnForProjectHooks(
            session: AgentTabSession,
            controller: any CodexSessionControlling
        ) async throws {
            if let dispatchOwnerToken = try await gateFirstTurnForProjectHooks(
                session: session,
                controller: controller
            ) {
                session.finishCodexHookGateOwnerDispatch(
                    token: dispatchOwnerToken,
                    succeeded: true
                )
            }
        }

        @_spi(TestSupport)
        public func test_retireCodexControllerInstance(session: AgentTabSession) {
            clearCodexControllerInstanceState(for: session)
        }

        func testStartCodexToolTracking(for session: AgentTabSession, runID: UUID) async {
            await startCodexToolTracking(for: session, runID: runID)
        }

        func testCodexToolTrackingWaiterCount(for session: AgentTabSession) -> Int {
            toolTrackingByTabID[session.tabID]?.pendingEventDeliveryWaiterCountForTesting ?? 0
        }

        func testFlushCodexToolTracking(for session: AgentTabSession) async {
            await toolTrackingByTabID[session.tabID]?.waitForPendingEventDeliveries()
        }

        func testEnqueueCodexToolTrackingBarrier(for session: AgentTabSession, _ operation: @escaping @Sendable () async -> Void) {
            toolTrackingByTabID[session.tabID]?.enqueueEventDeliveryBarrierForTesting(operation)
        }

        func testStopCodexToolTracking(for session: AgentTabSession) async {
            await stopCodexToolTrackingAndWait(for: session)
        }

        func test_handleCodexNativeEvent(
            _ event: CodexNativeSessionController.Event,
            session: AgentTabSession,
            sourceController: (any CodexSessionControlling)? = nil,
            dispatchedOnEventTask: Bool = false
        ) async {
            await handleCodexNativeEvent(
                event,
                session: session,
                sourceController: sourceController,
                dispatchedOnEventTask: dispatchedOnEventTask
            )
        }

        @_spi(TestSupport)
        public func test_codexActiveReattachReconciliationIsComplete(
            session: AgentTabSession
        ) -> Bool {
            activeCodexReattachReconciliationIsComplete(for: session)
        }

        @_spi(TestSupport)
        public func test_codexReattachReconciliationIsPending(
            session: AgentTabSession
        ) -> Bool {
            codexReattachReconciliationsByTabID[session.tabID] != nil
        }

        @_spi(TestSupport)
        public func test_settleQuietIdleRecovery(session: AgentTabSession, snapshot: CodexNativeSessionController.ThreadSnapshot) async {
            _ = await settleCodexIdleRecovery(session: session, snapshot: snapshot)
        }

        @_spi(TestSupport)
        public func test_attemptCodexStallRecovery(
            session: AgentTabSession
        ) async -> Bool {
            guard let runAttemptID = session.activeRunAttemptID else { return false }
            return switch await attemptCodexRecovery(
                session: session,
                trigger: .stallWatchdog,
                sourceController: session.codexController,
                expectedRunAttemptID: runAttemptID
            ) {
            case .unrecoverable:
                true
            case .recovered, .skipped:
                false
            }
        }

        @_spi(TestSupport)
        public func test_attemptCodexStreamRecovery(session: AgentTabSession) async -> Bool {
            guard let attemptID = session.activeRunAttemptID else { return false }
            if case .unrecoverable = await attemptCodexRecovery(
                session: session, trigger: .unexpectedStreamEnd,
                sourceController: session.codexController, expectedRunAttemptID: attemptID
            ) { return true }
            return false
        }

        @_spi(TestSupport)
        public static func test_mergeCommandRunningUpdates(
            existing: CodexNativeSessionController.CommandExecutionRunningUpdate,
            incoming: CodexNativeSessionController.CommandExecutionRunningUpdate
        ) -> CodexNativeSessionController.CommandExecutionRunningUpdate {
            let invocationID = incoming.invocationID ?? existing.invocationID
            let processID = incoming.processID ?? existing.processID
            let appendedOutput = mergeCommandRunningOutput(
                existing: existing.appendedOutput,
                incoming: incoming.appendedOutput
            )
            return .init(
                invocationID: invocationID,
                processID: processID,
                appendedOutput: appendedOutput,
                sealsAssistantBoundary: existing.sealsAssistantBoundary || incoming.sealsAssistantBoundary
            )
        }

        @_spi(TestSupport)
        public static var test_maxMergedCommandRunningOutputCharacters: Int {
            maxMergedCommandRunningOutputCharacters
        }

        @_spi(TestSupport)
        public static func test_collapseCodexModelOptions(
            _ options: [AgentModelOption]
        ) -> [AgentModelOption] {
            collapseCodexModelOptions(options)
        }

        @_spi(TestSupport)
        public static func test_shouldRetryCodexStartWithoutResume(
            existingRef: CodexNativeSessionController.SessionRef?,
            errorDescription: String
        ) -> Bool {
            let error = NSError(
                domain: "CodexAgentModeCoordinatorTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: errorDescription]
            )
            return shouldRetryCodexStartWithoutResume(existingRef: existingRef, error: error)
        }

        @_spi(TestSupport)
        public static func test_shouldRetryCodexStartWithoutResume(
            existingRef: CodexNativeSessionController.SessionRef?,
            method: String,
            code: Int?,
            message: String
        ) -> Bool {
            shouldRetryCodexStartWithoutResume(
                existingRef: existingRef,
                error: CodexAppServerClient.ClientError.requestFailed(.init(
                    method: method,
                    code: code,
                    message: message,
                    data: nil
                ))
            )
        }

        @_spi(TestSupport)
        public func test_hasPendingCodexStart(for session: AgentTabSession) -> Bool {
            pendingCodexStartsByTabID[session.tabID]?.sessionID == ObjectIdentifier(session)
        }

        @_spi(TestSupport)
        public func test_hasCodexToolTracking(for tabID: UUID) -> Bool {
            toolTrackingByTabID[tabID] != nil
        }

        @_spi(TestSupport)
        public func test_hasPendingCodexControllerRetirement(for tabID: UUID) -> Bool {
            codexControllerRetirementTaskByTabID[tabID] != nil
        }

        @_spi(TestSupport)
        public func test_installCodexToolTrackingPlaceholder(for tabID: UUID) {
            toolTrackingByTabID[tabID] = AgentToolTrackingController()
        }
    #endif

    func enqueueCommandExecutionRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession
    ) {
        let key = commandRunningUpdateKey(runningUpdate)
        let didMerge = session.pendingCommandRunningByKey[key] != nil
        if let existing = session.pendingCommandRunningByKey[key] {
            session.pendingCommandRunningByKey[key] = mergeCommandRunningUpdates(existing, with: runningUpdate)
        } else {
            session.pendingCommandRunningByKey[key] = runningUpdate
        }
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment("provider.codex.commandRunning.enqueue", tabID: session.tabID)
                if didMerge {
                    perfRecorder.increment("provider.codex.commandRunning.merge", tabID: session.tabID)
                }
                perfRecorder.event(
                    "provider.codex.commandRunning.enqueue",
                    tabID: session.tabID,
                    fields: [
                        "merged": String(didMerge),
                        "pendingKeys": String(session.pendingCommandRunningByKey.count),
                        "outputChars": String(runningUpdate.appendedOutput?.count ?? 0)
                    ]
                )
            }
        #endif
        let delayNanos = commandRunningCoalesceDelayNanos(for: runningUpdate)
        let usesLiveOutputDelay = delayNanos == commandRunningLiveOutputCoalesceDelayNanos
        if let existingTask = session.pendingCommandRunningFlushTask {
            guard session.pendingCommandRunningFlushUsesLiveOutputDelay, !usesLiveOutputDelay else { return }
            existingTask.cancel()
            session.pendingCommandRunningFlushTask = nil
        }
        session.pendingCommandRunningFlushUsesLiveOutputDelay = usesLiveOutputDelay
        session.pendingCommandRunningFlushTask = Task { [weak self, weak session] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled else { return }
            guard let self, let session else { return }
            flushCommandExecutionRunningUpdates(session: session)
        }
    }

    func flushCommandExecutionRunningUpdates(session: AgentTabSession) {
        #if DEBUG
            let diagnosticsStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningFlushUsesLiveOutputDelay = false
        guard !session.pendingCommandRunningByKey.isEmpty else { return }
        let updates = Array(session.pendingCommandRunningByKey.values)
        session.pendingCommandRunningByKey.removeAll()
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment("provider.codex.commandRunning.flush", tabID: session.tabID)
                perfRecorder.event(
                    "provider.codex.commandRunning.flushStart",
                    tabID: session.tabID,
                    fields: ["batchSize": String(updates.count)]
                )
            }
        #endif

        let observedAt = Date()
        var applyResult: LiveBashRunningApplyResult = .noChange
        for update in updates {
            applyResult.merge(applyLiveBashRunningUpdate(update, session: session, observedAt: observedAt))
            logCodex("[AgentModeVM][CodexUI] commandExecutionRunning invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)")
        }
        guard applyResult.didChange else {
            #if DEBUG
                if perfRecorder.isEnabled {
                    perfRecorder.increment("provider.codex.commandRunning.flushNoChange", tabID: session.tabID)
                    perfRecorder.event("provider.codex.commandRunning.flushNoChange", tabID: session.tabID, fields: ["batchSize": String(updates.count)])
                }
            #endif
            return
        }
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment("provider.codex.commandRunning.flushDidUpdate", tabID: session.tabID)
                if let diagnosticsStartMS {
                    perfRecorder.event(
                        "provider.codex.commandRunning.flushComplete",
                        tabID: session.tabID,
                        fields: [
                            "batchSize": String(updates.count),
                            "duration": perfRecorder.formatElapsedMS(since: diagnosticsStartMS),
                            "liveBash": String(session.bashLiveExecutionByKey.count)
                        ]
                    )
                }
            }
        #endif
        switch applyResult {
        case .noChange:
            break
        case .liveStateOnly:
            presentationRuntime.requestUIRefresh(for: session, scope: .transcriptRuntime)
        case .materializedTranscript:
            presentationRuntime.requestUIRefresh(for: session)
        }
    }
}
