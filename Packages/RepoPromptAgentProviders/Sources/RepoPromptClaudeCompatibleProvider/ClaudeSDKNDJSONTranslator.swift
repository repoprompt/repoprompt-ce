import CoreFoundation
import Foundation

public struct ClaudeSDKNDJSONTranslator {
    /// Existing non-rendering activity channel: retain lost/unparseable input without copying
    /// opaque provider data into text. Both translation entry points share this contract.
    private static let unrepresentedActivity = ClaudeProviderStreamResult(type: "event", text: nil)

    public private(set) var cliSessionID: String?
    /// The session's main model as `system/init` announced it, in the CLI's own naming (which keeps
    /// variant suffixes such as `[1m]`).
    private var initModel: String?
    /// The model the latest main-thread response named, in the API's naming. A live model switch
    /// announces no new `init`, so this is what keeps the session model current; once set it is the
    /// authority, and a later `init` never demotes it.
    private var responseModel: String?
    private var currentContentMessageID: String?
    private var toolNameByToolUseID: [String: String] = [:]
    private var invocationIDByToolUseID: [String: UUID] = [:]
    private let enableDebugLogging: Bool
    private let defersSizeFailuresToTerminalOwner: Bool
    private let treatsToolResultErrorsAsHostOwned: @Sendable (String) -> Bool

    public init(
        enableDebugLogging: Bool = false,
        defersSizeFailuresToTerminalOwner: Bool = false,
        treatsToolResultErrorsAsHostOwned: @escaping @Sendable (String) -> Bool = { _ in false }
    ) {
        self.enableDebugLogging = enableDebugLogging
        self.defersSizeFailuresToTerminalOwner = defersSizeFailuresToTerminalOwner
        self.treatsToolResultErrorsAsHostOwned = treatsToolResultErrorsAsHostOwned
    }

    #if DEBUG
        private func reasoningDebug(_ message: @autoclosure () -> String) {
            guard ClaudeReasoningExtractionFeature.isEnabled else { return }
            let line = "[ClaudeReasoningDebug][Translator] \(message())"
            ClaudeReasoningDebugLog.emit(line)
        }
    #else
        private func reasoningDebug(_ message: @autoclosure () -> String) {}
    #endif

    private func debugSnippet(_ text: String, limit: Int = 160) -> String {
        text
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(limit)
            .description
    }

    public mutating func parseNDJSONLine(_ lineData: Data) -> [ClaudeProviderStreamResult] {
        guard let trimmed = trimmedASCIIWhitespace(lineData), !trimmed.isEmpty else { return [] }
        guard let json = (try? JSONSerialization.jsonObject(with: trimmed)) as? [String: Any] else {
            if enableDebugLogging, let snippet = String(data: trimmed.prefix(160), encoding: .utf8) {
                print("[DEBUG] ClaudeSDKTranslator: Skipping non-object payload: \(snippet)")
            }
            return [Self.unrepresentedActivity]
        }
        return parseMessageDictionary(json)
    }

    /// Translates a DTO stream payload returned by `ClaudeSDKProtocolCodec.decodeLine(_:)`.
    public mutating func parseStreamPayload(_ payload: [String: ClaudeProviderJSONValue]) -> [ClaudeProviderStreamResult] {
        parseMessageDictionary(payload.mapValues { $0.foundationObject() })
    }

    private mutating func parseMessageDictionary(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        if let sessionID = firstString(in: json, keys: ["session_id", "sessionId"]) {
            cliSessionID = sessionID
        }
        let type = (json["type"] as? String) ?? ""
        if type == "system", (json["subtype"] as? String)?.lowercased() == "init" { currentContentMessageID = nil }
        switch type {
        case "system":
            return parseSystemMessage(json)
        case "assistant", "message":
            if defersSizeFailuresToTerminalOwner, ClaudeSDKSizeFailure.isSyntheticRejection(json) { return [Self.unrepresentedActivity] }
            return parseAssistantMessage(json)
        case "user":
            return parseUserMessage(json)
        case "stream_event":
            return parseStreamEvent(json)
        case "tool_use":
            return parseTopLevelToolUse(json)
        case "tool_result":
            return parseTopLevelToolResult(json)
        case "result":
            return parseResultMessage(json)
        case "tool_progress":
            return parseToolProgressMessage(json)
        case "auth_status":
            return parseAuthStatusMessage(json)
        case "tool_use_summary":
            return parseToolUseSummaryMessage(json)
        case "rate_limit_event":
            return parseRateLimitEventMessage(json)
        case "error":
            if let message = firstString(in: json, keys: ["error", "message"]), !message.isEmpty {
                return [ClaudeProviderStreamResult(type: "error", text: message)]
            }
            return [Self.unrepresentedActivity]
        default:
            return [Self.unrepresentedActivity]
        }
    }

    private mutating func parseSystemMessage(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        let subtype = (json["subtype"] as? String)?.lowercased()
        if subtype == "init" {
            if let sessionID = firstString(in: json, keys: ["session_id", "sessionId"]) {
                cliSessionID = sessionID
            }
            if !isSubagentMessage(json) {
                if let model = Self.modelName(json["model"]) { initModel = model }
            }
            return [ClaudeProviderStreamResult(type: ClaudeProviderStreamResult.lifecycleType, text: "initialized")]
        }

        if subtype == "status" {
            let status = firstString(in: json, keys: ["status"])?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var fragments: [String] = []
            if let status, !status.isEmpty, status != "null" {
                if status.caseInsensitiveCompare("compacting") == .orderedSame {
                    fragments.append("Compacting context")
                } else {
                    fragments.append(status)
                }
            }
            guard !fragments.isEmpty else { return [Self.unrepresentedActivity] }
            return [ClaudeProviderStreamResult(type: "status", text: fragments.joined(separator: " — "))]
        }

        if subtype == "task_started" {
            let taskID = firstString(in: json, keys: ["task_id"])
            let description = firstString(in: json, keys: ["description"])
            let fragments = ["Task started", taskID, description]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return fragments.isEmpty ? [] : [ClaudeProviderStreamResult(type: "system", text: fragments.joined(separator: " — "))]
        }

        if subtype == "task_notification" {
            let taskID = firstString(in: json, keys: ["task_id"])
            let status = firstString(in: json, keys: ["status"])
            let summary = firstString(in: json, keys: ["summary"])
            let fragments = ["Task update", taskID, status, summary]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return fragments.isEmpty ? [] : [ClaudeProviderStreamResult(type: "system", text: fragments.joined(separator: " — "))]
        }

        if subtype == "compact_boundary" {
            guard !isSubagentMessage(json) else { return [Self.unrepresentedActivity] }
            let metadata = (json["compact_metadata"] as? [String: Any]) ?? [:]
            let trigger = firstString(in: metadata, keys: ["trigger"])
            let preTokens = numberToInt(metadata["pre_tokens"])
            var fragments = ["Context compacted"]
            if let trigger, !trigger.isEmpty {
                fragments.append("trigger: \(trigger)")
            }
            if let preTokens, preTokens > 0 {
                fragments.append("at ~\(preTokens) tokens")
            }
            return [ClaudeProviderStreamResult(type: "system", text: fragments.joined(separator: " — "))]
        }

        // Claude Code lifecycle: session_state_changed (running / idle / etc.)
        if subtype == "session_state_changed" {
            let state = firstString(
                in: json,
                keys: ["session_state", "sessionState", "state", "current_state", "currentState"]
            )?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard let state, !state.isEmpty else { return [Self.unrepresentedActivity] }
            return [ClaudeProviderStreamResult(type: "session_state_changed", text: state)]
        }

        // Claude Code lifecycle: task_progress — used for run-state status updates, not transcript rows
        if subtype == "task_progress" {
            let fragments: [String] = ["message", "text", "summary", "description", "status"]
                .compactMap { key in
                    firstString(in: json, keys: [key])?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                .filter { !$0.isEmpty }
            guard !fragments.isEmpty else {
                // Fall back to task_id if no descriptive text is available
                if let taskID = firstString(in: json, keys: ["task_id", "taskId"]),
                   !taskID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    return [ClaudeProviderStreamResult(type: "task_progress", text: "Task \(taskID.trimmingCharacters(in: .whitespacesAndNewlines))")]
                }
                return [Self.unrepresentedActivity]
            }
            return [ClaudeProviderStreamResult(type: "task_progress", text: fragments.joined(separator: " — "))]
        }

        if subtype == "informational" {
            if let content = firstString(in: json, keys: ["content", "message"])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !content.isEmpty
            {
                return [ClaudeProviderStreamResult(type: "system", text: content)]
            }
            return [Self.unrepresentedActivity]
        }

        if let message = firstString(in: json, keys: ["message"]), !message.isEmpty {
            return [ClaudeProviderStreamResult(type: "system", text: message)]
        }
        return [Self.unrepresentedActivity]
    }

    private mutating func parseAssistantMessage(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        let payload = (json["message"] as? [String: Any]) ?? json
        let unrepresentedStop = Self.hasUnrepresentedStopReason(payload)
        if !isSubagentMessage(json), let messageID = payload["id"] as? String { currentContentMessageID = messageID }
        if !isSubagentMessage(json) {
            if let model = Self.modelName(payload["model"]) { responseModel = model }
        }
        let usageResult: ClaudeProviderStreamResult? = {
            // A sub-agent's usage describes its own context, not this session's.
            guard !isSubagentMessage(json),
                  let usage = parseUsage(payload["usage"] as? [String: Any])
            else { return nil }
            return ClaudeProviderStreamResult(
                type: "usage",
                text: nil,
                promptTokens: usage.inputTokens,
                completionTokens: usage.outputTokens,
                contextUsedTokens: usage.contextUsedTokens
            )
        }()
        guard let content = payload["content"] as? [Any] else {
            var fallbackResults = usageResult.map { [$0] } ?? []
            if unrepresentedStop { fallbackResults.append(Self.unrepresentedActivity) }
            if let text = payload["content"] as? String {
                if !text.isEmpty { fallbackResults.append(ClaudeProviderStreamResult(type: "content", text: text, contentMessageID: currentContentMessageID)) }
            } else {
                fallbackResults.append(Self.unrepresentedActivity)
            }
            return fallbackResults
        }

        var results: [ClaudeProviderStreamResult] = []
        if unrepresentedStop { results.append(Self.unrepresentedActivity) }
        if let usageResult {
            results.append(usageResult)
        }
        for item in content {
            guard let block = item as? [String: Any], let type = block["type"] as? String else {
                results.append(Self.unrepresentedActivity)
                continue
            }
            #if DEBUG
                if ClaudeReasoningExtractionFeature.isEnabled {
                    reasoningDebug("assistant content block type=\(type) keys=\(block.keys.sorted())")
                }
            #endif
            switch type {
            case "text":
                guard let text = block["text"] as? String else {
                    results.append(Self.unrepresentedActivity)
                    continue
                }
                if !text.isEmpty {
                    results.append(ClaudeProviderStreamResult(type: "content", text: text, contentMessageID: currentContentMessageID))
                }
            case "thinking":
                guard let text = block["thinking"] as? String else {
                    results.append(Self.unrepresentedActivity)
                    continue
                }
                guard ClaudeReasoningExtractionFeature.isEnabled else { continue }
                if !text.isEmpty {
                    reasoningDebug("assistant thinking block mapped len=\(text.count) snippet=\(debugSnippet(text))")
                    results.append(ClaudeProviderStreamResult(type: "reasoning", text: nil, reasoning: text))
                } else {
                    reasoningDebug("assistant thinking block missing/empty thinking field keys=\(block.keys.sorted())")
                }
            case "tool_use":
                let toolName = (block["name"] as? String) ?? "tool"
                let toolUseID = toolUseID(in: block)
                if let toolUseID, !toolUseID.isEmpty {
                    toolNameByToolUseID[toolUseID] = toolName
                }
                let invocationID = resolveInvocationID(for: toolUseID)
                let input = (block["input"] as? [String: Any]) ?? [:]
                let inputJSON = serializeJSONObjectString(input)
                results.append(
                    ClaudeProviderStreamResult(
                        type: "tool_call",
                        text: nil,
                        toolName: toolName,
                        toolArgs: inputJSON,
                        toolInvocationID: invocationID, claudeToolUseID: toolUseID,
                        toolArgsJSON: inputJSON
                    )
                )
            case "tool_result":
                let toolUseID = toolUseID(in: block)
                let toolName = resolveToolName(
                    rawName: block["name"] as? String,
                    toolUseID: toolUseID
                )
                let isError = inferToolResultError(from: block, toolName: toolName)
                let output = serializeToolResultContent(block["content"])
                let invocationID = resolveInvocationID(for: toolUseID)
                results.append(
                    ClaudeProviderStreamResult(
                        type: "tool_result",
                        text: nil,
                        toolName: toolName,
                        toolOutput: output,
                        toolInvocationID: invocationID, claudeToolUseID: toolUseID,
                        toolResultJSON: output,
                        toolIsError: isError
                    )
                )
            default:
                results.append(Self.unrepresentedActivity)
            }
        }
        return results
    }

    private mutating func parseUserMessage(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        let payload = (json["message"] as? [String: Any]) ?? json
        guard let content = payload["content"] as? [Any], !content.isEmpty else { return [Self.unrepresentedActivity] }
        // Preserve positive harness evidence; only the app's accepted same-run declaration can make it neutral.
        if let synthetic = json["isSynthetic"] as? NSNumber, CFGetTypeID(synthetic) == CFBooleanGetTypeID(), synthetic.boolValue,
           content.count == 1, let block = content[0] as? [String: Any], block["type"] as? String == "text",
           let text = block["text"] as? String,
           text.utf8.elementsEqual("[Your previous response had no visible output. Please continue and produce a user-visible response.]".utf8)
        {
            return [ClaudeProviderStreamResult(type: "harness_empty_output_reprompt_candidate", text: nil)]
        }
        var results: [ClaudeProviderStreamResult] = []
        for item in content {
            guard let block = item as? [String: Any],
                  let type = block["type"] as? String,
                  type == "tool_result"
            else {
                results.append(Self.unrepresentedActivity)
                continue
            }
            let toolUseID = toolUseID(in: block)
            let toolName = resolveToolName(
                rawName: block["name"] as? String,
                toolUseID: toolUseID
            )
            let isError = inferToolResultError(from: block, toolName: toolName)
            let output = serializeToolResultContent(block["content"])
            let invocationID = resolveInvocationID(for: toolUseID)
            results.append(
                ClaudeProviderStreamResult(
                    type: "tool_result",
                    text: nil,
                    toolName: toolName,
                    toolOutput: output,
                    toolInvocationID: invocationID, claudeToolUseID: toolUseID,
                    toolResultJSON: output,
                    toolIsError: isError
                )
            )
        }
        return results
    }

    private mutating func parseStreamEvent(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        guard let event = json["event"] as? [String: Any] else {
            #if DEBUG
                if ClaudeReasoningExtractionFeature.isEnabled {
                    reasoningDebug("stream_event missing event object keys=\(json.keys.sorted())")
                }
            #endif
            return [Self.unrepresentedActivity]
        }
        guard let eventType = event["type"] as? String else {
            #if DEBUG
                if ClaudeReasoningExtractionFeature.isEnabled {
                    reasoningDebug("stream_event missing event.type keys=\(event.keys.sorted())")
                }
            #endif
            return [Self.unrepresentedActivity]
        }
        #if DEBUG
            if ClaudeReasoningExtractionFeature.isEnabled {
                reasoningDebug("stream_event type=\(eventType) keys=\(event.keys.sorted())")
            }
        #endif

        switch eventType {
        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any], let deltaType = delta["type"] as? String else {
                #if DEBUG
                    if ClaudeReasoningExtractionFeature.isEnabled {
                        reasoningDebug("content_block_delta missing delta/type keys=\(event.keys.sorted())")
                    }
                #endif
                return [Self.unrepresentedActivity]
            }
            #if DEBUG
                if ClaudeReasoningExtractionFeature.isEnabled {
                    reasoningDebug("content_block_delta deltaType=\(deltaType) deltaKeys=\(delta.keys.sorted())")
                }
            #endif
            switch deltaType {
            case "text_delta":
                guard let text = delta["text"] as? String else { return [Self.unrepresentedActivity] }
                if !text.isEmpty {
                    return [ClaudeProviderStreamResult(type: "content", text: text, contentMessageID: currentContentMessageID)]
                }
            case "thinking_delta":
                guard let text = delta["thinking"] as? String else { return [Self.unrepresentedActivity] }
                guard ClaudeReasoningExtractionFeature.isEnabled else { return [] }
                if !text.isEmpty {
                    reasoningDebug("thinking_delta mapped len=\(text.count) snippet=\(debugSnippet(text))")
                    return [ClaudeProviderStreamResult(type: "reasoning", text: nil, reasoning: text)]
                }
                reasoningDebug("thinking_delta missing/empty thinking field deltaKeys=\(delta.keys.sorted())")
            case "signature_delta":
                // Known non-text output framing; an absent/malformed signature is not framing.
                return delta["signature"] is String ? [] : [Self.unrepresentedActivity]
            default:
                #if DEBUG
                    if ClaudeReasoningExtractionFeature.isEnabled {
                        reasoningDebug("unsupported content_block_delta deltaType=\(deltaType)")
                    }
                #endif
                return [Self.unrepresentedActivity]
            }
            return []

        case "content_block_start":
            guard let block = event["content_block"] as? [String: Any] else { return [Self.unrepresentedActivity] }
            switch block["type"] as? String {
            case "text": return block["text"] is String ? [] : [Self.unrepresentedActivity]
            case "thinking": return block["thinking"] is String ? [] : [Self.unrepresentedActivity]
            default: return [Self.unrepresentedActivity]
            }

        case "content_block_stop":
            return []

        case "message_start":
            guard let message = event["message"] as? [String: Any] else { return [Self.unrepresentedActivity] }
            guard !isSubagentMessage(json) else { return [] }
            if let messageID = message["id"] as? String { currentContentMessageID = messageID }
            if let model = Self.modelName(message["model"]) { responseModel = model }
            guard let usage = parseUsage(message["usage"] as? [String: Any]) else {
                return []
            }
            return [
                ClaudeProviderStreamResult(
                    type: "usage",
                    text: nil,
                    promptTokens: usage.inputTokens,
                    completionTokens: usage.outputTokens,
                    contextUsedTokens: usage.contextUsedTokens
                )
            ]

        case "message_delta":
            var results: [ClaudeProviderStreamResult] = []
            if !isSubagentMessage(json), let usage = parseUsage(event["usage"] as? [String: Any]) {
                results.append(
                    ClaudeProviderStreamResult(
                        type: "usage",
                        text: nil,
                        promptTokens: usage.inputTokens,
                        completionTokens: usage.outputTokens,
                        contextUsedTokens: usage.contextUsedTokens
                    )
                )
            }
            guard let delta = event["delta"] as? [String: Any] else {
                return [Self.unrepresentedActivity] + results
            }
            if Self.hasUnrepresentedStopReason(delta) {
                results.append(Self.unrepresentedActivity)
            }
            // A sub-agent's stop ends its own response, not one of this session's: forwarding it would
            // run this session's turn finalization mid-turn.
            if !isSubagentMessage(json),
               let stopReason = firstString(in: delta, keys: ["stop_reason", "stopReason"]),
               !stopReason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                results.append(ClaudeProviderStreamResult(type: "message_stop", text: nil, stopReason: stopReason))
            }
            return results

        case "message_stop":
            guard !isSubagentMessage(json) else { return [] }
            return [ClaudeProviderStreamResult(type: "message_stop", text: nil)]

        default:
            return [Self.unrepresentedActivity]
        }
    }

    private mutating func parseTopLevelToolUse(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        let toolName = firstString(in: json, keys: ["tool_name", "toolName", "name"]) ?? "tool"
        let toolUseID = toolUseID(in: json)
        if let toolUseID, !toolUseID.isEmpty {
            toolNameByToolUseID[toolUseID] = toolName
        }
        let invocationID = resolveInvocationID(for: toolUseID)
        let args = extractDictionary(json["tool_args"] ?? json["toolArgs"] ?? json["input"] ?? json["arguments"])
        let argsJSON = serializeJSONObjectString(args)
        return [ClaudeProviderStreamResult(type: "tool_call", text: nil, toolName: toolName, toolArgs: argsJSON, toolInvocationID: invocationID, claudeToolUseID: toolUseID, toolArgsJSON: argsJSON)]
    }

    private mutating func parseTopLevelToolResult(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        let toolUseID = toolUseID(in: json)
        let resultPayload = json["tool_result"]
            ?? json["toolResult"]
            ?? json["content"]
            ?? json["result"]
            ?? json["output"]
            ?? json["response"]
        let output = serializeToolResultContent(resultPayload)
        let toolName = resolveToolName(
            rawName: firstString(in: json, keys: ["tool_name", "toolName", "name"]),
            toolUseID: toolUseID
        )
        let invocationID = resolveInvocationID(for: toolUseID)
        let isError = inferToolResultError(from: json, toolName: toolName, resultPayload: resultPayload)
        return [ClaudeProviderStreamResult(type: "tool_result", text: nil, toolName: toolName, toolOutput: output, toolInvocationID: invocationID, claudeToolUseID: toolUseID, toolResultJSON: output, toolIsError: isError)]
    }

    private mutating func parseResultMessage(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        let usage = parseUsage(json["usage"] as? [String: Any])
        let modelContextWindow = parseModelContextWindow(json["modelUsage"] as? [String: Any])
        let cost = json["total_cost_usd"] as? Double
        let stopReason = firstString(in: json, keys: ["stop_reason", "stopReason"])
        let resultSubtype = firstString(in: json, keys: ["subtype"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let isError = boolValue(in: json, keys: ["is_error", "isError"]) == true
        let resultSessionID = firstString(in: json, keys: ["session_id", "sessionId"])
        if let resultSessionID {
            cliSessionID = resultSessionID
        }

        var results: [ClaudeProviderStreamResult] = []
        let sizeFailure = defersSizeFailuresToTerminalOwner ? ClaudeSDKSizeFailure.classifyResult(json) : nil
        let resultErrors = extractResultErrorMessages(from: json)
        let shouldEmitResultError = isError
            || (resultSubtype?.contains("error") ?? false)
            || !resultErrors.isEmpty
        let shouldSuppressResultError = shouldSuppressResultErrorEmission(
            subtype: resultSubtype,
            stopReason: stopReason,
            errors: resultErrors
        )
        // Completion metadata cannot erase an unparseable result or a failed/refused close,
        // even when a known abort artifact intentionally has no user-facing error string.
        if resultSubtype != "success" || isError || Self.hasUnrepresentedStopReason(json)
            || (json["result"] != nil && !(json["result"] is String))
            || (shouldEmitResultError && shouldSuppressResultError)
        {
            results.append(Self.unrepresentedActivity)
        }
        if sizeFailure == nil, shouldEmitResultError,
           !shouldSuppressResultError,
           let errorMessage = resultErrors.first,
           !errorMessage.isEmpty
        {
            results.append(ClaudeProviderStreamResult(type: "error", text: errorMessage))
        }
        if sizeFailure == nil || sizeFailure?.kind == .generationContextLimit || sizeFailure?.kind == .outputLimit,
           let finalText = json["result"] as? String, !finalText.isEmpty
        {
            results.append(ClaudeProviderStreamResult(type: "final_content", text: finalText, contentMessageID: currentContentMessageID))
        }
        // Note: contextUsedTokens is intentionally nil here. Claude's result.usage is an aggregate
        // billed-turn total, not a live context snapshot. Live context snapshots come from stream
        // usage events (message_start / message_delta) and are tracked separately by the estimator.
        results.append(
            ClaudeProviderStreamResult(
                type: "message_stop",
                text: nil,
                promptTokens: usage?.inputTokens,
                completionTokens: usage?.outputTokens,
                cost: cost,
                providerSessionID: cliSessionID,
                stopReason: stopReason,
                modelContextWindow: modelContextWindow
            )
        )
        return results
    }

    private mutating func parseToolProgressMessage(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        let toolName = firstString(in: json, keys: ["tool_name", "toolName", "name"])
        let status = firstString(in: json, keys: ["status", "stage"])
        let detail = firstString(in: json, keys: ["message", "text", "progress"])
        let fragments = [toolName, status, detail].compactMap { value -> String? in
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                return nil
            }
            return value
        }
        guard !fragments.isEmpty else { return [Self.unrepresentedActivity] }
        let text = fragments.joined(separator: " — ")
        return [ClaudeProviderStreamResult(type: "tool_progress", text: text, toolName: toolName)]
    }

    private mutating func parseAuthStatusMessage(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        if let isAuthenticating = json["isAuthenticating"] as? Bool {
            let output = (json["output"] as? [String])?
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let error = firstString(in: json, keys: ["error"])
            var fragments: [String] = [isAuthenticating ? "Authenticating" : "Authenticated"]
            if let output, !output.isEmpty {
                fragments.append(output)
            }
            if let error, !error.isEmpty {
                fragments.append(error)
            }
            let text = fragments.joined(separator: " — ")
            return [ClaudeProviderStreamResult(type: "auth_status", text: text)]
        }

        let status = firstString(in: json, keys: ["status", "auth_status", "authStatus"])
        let message = firstString(in: json, keys: ["message", "text", "detail"])
        let parts = [status, message].compactMap { value -> String? in
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
                return nil
            }
            return value
        }
        guard !parts.isEmpty else { return [Self.unrepresentedActivity] }
        let text = parts.joined(separator: " — ")
        return [ClaudeProviderStreamResult(type: "auth_status", text: text)]
    }

    private mutating func parseToolUseSummaryMessage(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        guard let summary = firstString(in: json, keys: ["summary"]), !summary.isEmpty else {
            return [Self.unrepresentedActivity]
        }
        return [ClaudeProviderStreamResult(type: "system", text: "Tool summary — \(summary)")]
    }

    private mutating func parseRateLimitEventMessage(_ json: [String: Any]) -> [ClaudeProviderStreamResult] {
        guard let info = json["rate_limit_info"] as? [String: Any] else { return [Self.unrepresentedActivity] }
        let status = firstString(in: info, keys: ["status"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        // "allowed" is a routine telemetry event and should not clutter transcript UI.
        guard status != "allowed" else { return [] }
        let rateLimitType = firstString(in: info, keys: ["rateLimitType", "rate_limit_type"])
        let overageStatus = firstString(in: info, keys: ["overageStatus", "overage_status"])
        let fragments = ["Rate limit", status, rateLimitType, overageStatus]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !fragments.isEmpty else { return [Self.unrepresentedActivity] }
        return [ClaudeProviderStreamResult(type: "system", text: fragments.joined(separator: " — "))]
    }

    /// Only known normal/intermediate stops are framing. A refusal, truncation or unknown
    /// provided reason must survive even when an outer result reports success.
    private static func hasUnrepresentedStopReason(_ payload: [String: Any]) -> Bool {
        ["stop_reason", "stopReason"].contains { key in
            guard let value = payload[key], !(value is NSNull) else { return false }
            guard let reason = value as? String else { return true }
            return !["end_turn", "stop_sequence", "tool_use"].contains(reason)
        }
    }

    private func firstString(in json: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = json[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private func extractResultErrorMessages(from json: [String: Any]) -> [String] {
        var messages: [String] = []

        if let errors = json["errors"] as? [Any] {
            for entry in errors {
                switch entry {
                case let message as String:
                    let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        messages.append(trimmed)
                    }
                case let object as [String: Any]:
                    if let message = firstString(in: object, keys: ["message", "error"])?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                        !message.isEmpty
                    {
                        messages.append(message)
                    }
                default:
                    continue
                }
            }
        }

        if let explicit = firstString(in: json, keys: ["error", "message"])?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !explicit.isEmpty,
            !messages.contains(explicit)
        {
            messages.append(explicit)
        }

        return messages
    }

    private func shouldSuppressResultErrorEmission(
        subtype: String?,
        stopReason: String?,
        errors: [String]
    ) -> Bool {
        guard !errors.isEmpty else { return false }
        if isInterruptedTurnSignal(subtype) || isInterruptedTurnSignal(stopReason) {
            return true
        }
        let normalizedErrors = errors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !normalizedErrors.isEmpty else { return false }
        // Suppress when ALL errors are recognizable abort/interrupt artifacts.
        // This covers JSON parse errors from killed tool processes, the bundled CLI
        // stack trace variant, non-fatal lock warnings, and MCP abort errors.
        return normalizedErrors.allSatisfy { message in
            isInterruptedTurnSignal(message) || ClaudeAbortArtifactFilter.shouldSuppressUserFacingError(message)
        }
    }

    private func isInterruptedTurnSignal(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty
        else {
            return false
        }
        return value.contains("interrupt")
            || value.contains("cancel")
            || value.contains("aborted")
            || value.contains("request was aborted")
    }

    private func toolUseID(in json: [String: Any]) -> String? {
        firstString(in: json, keys: ["tool_use_id", "toolUseId", "toolUseID", "id"])
    }

    private mutating func resolveToolName(rawName: String?, toolUseID: String?) -> String {
        let trimmedRaw = rawName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mapped = toolUseID.flatMap { toolNameByToolUseID[$0] }
        let resolved = trimmedRaw?.isEmpty == false ? trimmedRaw! : (mapped ?? "tool")
        if let toolUseID, !toolUseID.isEmpty,
           !resolved.isEmpty,
           resolved != "tool"
        {
            toolNameByToolUseID[toolUseID] = resolved
        }
        return resolved
    }

    private func inferToolResultError(
        from payload: [String: Any],
        toolName: String,
        resultPayload: Any? = nil
    ) -> Bool? {
        if treatsToolResultErrorsAsHostOwned(toolName) {
            // RepoPrompt MCP tool status is tracked by the completion handler.
            return nil
        }

        if let explicit = boolValue(in: payload, keys: ["is_error", "isError"]) {
            return explicit
        }
        if let inferred = inferToolResultErrorSignal(from: payload) {
            return inferred
        }
        if let inferred = inferToolResultErrorSignal(from: resultPayload) {
            return inferred
        }
        return nil
    }

    private func inferToolResultErrorSignal(from value: Any?) -> Bool? {
        switch value {
        case let object as [String: Any]:
            return inferToolResultErrorSignal(fromObject: object)
        case let array as [Any]:
            var sawSuccessSignal = false
            for element in array {
                if let inferred = inferToolResultErrorSignal(from: element) {
                    if inferred {
                        return true
                    }
                    sawSuccessSignal = true
                }
            }
            return sawSuccessSignal ? false : nil
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}"))
                || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
                let data = trimmed.data(using: .utf8),
                let json = try? JSONSerialization.jsonObject(with: data)
            {
                return inferToolResultErrorSignal(from: json)
            }
            return nil
        default:
            return nil
        }
    }

    private func inferToolResultErrorSignal(fromObject object: [String: Any]) -> Bool? {
        if let explicit = boolValue(in: object, keys: ["is_error", "isError"]) {
            return explicit
        }

        if let status = firstString(in: object, keys: ["status", "result", "outcome", "state", "subtype"]),
           let statusInference = inferStatusError(from: status)
        {
            return statusInference
        }

        if let exitCode = intValue(in: object, keys: ["exitCode", "exit_code", "code"]) {
            if exitCode == 0 { return false }
            if exitCode > 0 { return true }
        }

        if let error = firstString(in: object, keys: ["error", "error_message", "errorMessage"]),
           !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return true
        }
        if let errors = object["errors"] as? [Any], !errors.isEmpty {
            return true
        }
        if boolValue(in: object, keys: ["success", "ok"]) == true {
            return false
        }

        let nestedKeys = [
            "tool_result", "toolResult", "result", "output", "response",
            "content", "payload", "data", "value", "tool_use_result", "toolUseResult"
        ]
        for key in nestedKeys {
            if let inferred = inferToolResultErrorSignal(from: object[key]) {
                return inferred
            }
        }

        if let contentBlocks = object["content"] as? [Any], !contentBlocks.isEmpty {
            return false
        }
        return nil
    }

    private func inferStatusError(from value: String) -> Bool? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ok", "success", "succeeded", "complete", "completed":
            false
        case "error", "failed", "failure", "rejected", "denied", "cancelled", "canceled":
            true
        default:
            nil
        }
    }

    private func boolValue(in object: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            if let value = object[key] as? Bool {
                return value
            }
            if let number = object[key] as? NSNumber {
                return number.boolValue
            }
            if let text = object[key] as? String {
                switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "true", "1", "yes", "y":
                    return true
                case "false", "0", "no", "n":
                    return false
                default:
                    break
                }
            }
        }
        return nil
    }

    private func intValue(in object: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let value = object[key] as? Int {
                return value
            }
            if let number = object[key] as? NSNumber {
                return number.intValue
            }
            if let text = object[key] as? String,
               let parsed = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return parsed
            }
        }
        return nil
    }

    private mutating func resolveInvocationID(for toolUseID: String?) -> UUID? {
        guard let toolUseID, !toolUseID.isEmpty else { return nil }
        if let existing = invocationIDByToolUseID[toolUseID] {
            return existing
        }
        let generated = UUID()
        invocationIDByToolUseID[toolUseID] = generated
        return generated
    }

    private func serializeJSONObjectString(_ value: [String: Any]) -> String? {
        guard !value.isEmpty, JSONSerialization.isValidJSONObject(value) else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func serializeToolResultContent(_ value: Any?) -> String {
        guard let value else { return "" }
        if let text = value as? String {
            return text
        }
        if let blocks = value as? [[String: Any]] {
            let textBlocks = blocks.compactMap { block -> String? in
                let blockType = (block["type"] as? String)?.lowercased()
                if blockType == "text" || blockType == "output_text" {
                    return block["text"] as? String
                }
                return nil
            }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            if !textBlocks.isEmpty {
                return textBlocks.joined(separator: "\n")
            }
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8)
        {
            return text
        }
        return String(describing: value)
    }

    private func extractString(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            return string
        case let dict as [String: Any]:
            if let text = dict["text"] as? String { return text }
            return nil
        case let array as [Any]:
            return array.compactMap { extractString($0) }.joined(separator: "")
        default:
            return nil
        }
    }

    private func extractDictionary(_ value: Any?) -> [String: Any] {
        value as? [String: Any] ?? [:]
    }

    /// Whether a stream message comes from a sub-agent (Task tool) rather than this session's main
    /// thread: the SDK tags those with the invoking tool use's ID.
    private func isSubagentMessage(_ json: [String: Any]) -> Bool {
        guard let parent = firstString(in: json, keys: ["parent_tool_use_id", "parentToolUseId"]) else { return false }
        return !parent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A usable model name, or `nil` for missing and placeholder names: the CLI tags messages it
    /// makes up itself (API errors, interruptions) with `<synthetic>`.
    private static func modelName(_ value: Any?) -> String? {
        guard let model = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty,
              !model.hasPrefix("<")
        else { return nil }
        return model
    }

    /// This session's context window from `result.modelUsage`, which is keyed by model (in the CLI's
    /// naming) and can also list auxiliary models used during the turn, for example a smaller model
    /// for a sub-task. It is unknown rather than guessed from dictionary order whenever the entries
    /// do not identify it:
    /// - Once a response has named the model, a name carrying an explicit variant takes that entry;
    ///   otherwise the entries for that model, ignoring variant suffixes, must agree on one window.
    ///   Responses usually name the model without the suffix, so a session that used both `model`
    ///   and `model[1m]` cannot tell which is current. A response name matching no entry identifies
    ///   nothing.
    /// - Before that, the `init` name is the CLI's own: a lone entry is taken as the session model's
    ///   whatever it is called (compatible backends may report it under another name), then its exact
    ///   entry, then a unique window among same-model entries.
    /// - With no model known at all, only a window every entry agrees on stands.
    private func parseModelContextWindow(_ value: [String: Any]?) -> Int? {
        guard let value else { return nil }
        var windows: [String: Int] = [:]
        for (model, usageAny) in value {
            guard let usage = usageAny as? [String: Any],
                  let contextWindow = numberToInt(usage["contextWindow"]),
                  contextWindow > 0
            else { continue }
            windows[model] = contextWindow
        }
        func sameModelWindows(_ model: String) -> Set<Int> {
            let base = Self.baseModelID(model)
            return Set(windows.filter { Self.baseModelID($0.key) == base }.values)
        }
        if let responseModel {
            // A response naming an explicit variant identifies that variant's entry.
            if Self.baseModelID(responseModel) != responseModel, let window = windows[responseModel] {
                return window
            }
            let candidates = sameModelWindows(responseModel)
            return candidates.count == 1 ? candidates.first : nil
        }
        if let initModel {
            if value.count == 1, windows.count == 1 {
                return windows.values.first
            }
            if let window = windows[initModel] {
                return window
            }
            let candidates = sameModelWindows(initModel)
            return candidates.count == 1 ? candidates.first : nil
        }
        let distinct = Set(windows.values)
        return distinct.count == 1 ? distinct.first : nil
    }

    /// A model ID without a trailing bracketed variant such as `[1m]`.
    private static func baseModelID(_ model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("]"), let open = trimmed.lastIndex(of: "[") else { return trimmed }
        return String(trimmed[..<open])
    }

    private func parseUsage(_ value: [String: Any]?) -> TokenUsage? {
        guard let value else { return nil }

        let input = numberToInt(value["input_tokens"]) ?? numberToInt(value["inputTokens"])
        let output = numberToInt(value["output_tokens"]) ?? numberToInt(value["outputTokens"])
        let cacheRead = numberToInt(value["cache_read_input_tokens"]) ?? numberToInt(value["cacheReadInputTokens"])
        let cacheCreation = numberToInt(value["cache_creation_input_tokens"]) ?? numberToInt(value["cacheCreationInputTokens"])

        let hasAnyUsageField = input != nil || output != nil || cacheRead != nil || cacheCreation != nil
        guard hasAnyUsageField else { return nil }

        let normalizedInput = max(0, input ?? 0)
        let normalizedOutput = max(0, output ?? 0)
        let hasContextBreakdown = input != nil || cacheRead != nil || cacheCreation != nil
        let contextUsedTokens: Int? = hasContextBreakdown
            ? saturatedNonNegativeSum(normalizedInput, max(0, cacheRead ?? 0), max(0, cacheCreation ?? 0))
            : nil

        return TokenUsage(
            inputTokens: normalizedInput,
            outputTokens: normalizedOutput,
            contextUsedTokens: contextUsedTokens
        )
    }

    private func saturatedNonNegativeSum(_ values: Int...) -> Int {
        var total = 0
        for value in values {
            let nonNegative = max(0, value)
            let result = total.addingReportingOverflow(nonNegative)
            if result.overflow {
                return Int.max
            }
            total = result.partialValue
        }
        return total
    }

    private func numberToInt(_ value: Any?) -> Int? {
        switch value {
        case let int as Int:
            return int
        case let double as Double:
            guard double.isFinite else { return nil }
            return Int(exactly: double)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            if let exactInteger = Int(number.stringValue) {
                return exactInteger
            }
            let double = number.doubleValue
            guard double.isFinite else { return nil }
            return Int(exactly: double)
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if let int = Int(trimmed) {
                return int
            }
            guard let double = Double(trimmed), double.isFinite else { return nil }
            return Int(exactly: double)
        default:
            return nil
        }
    }
}
