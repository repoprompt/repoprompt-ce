import CryptoKit
import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

package enum ACPRuntimeEventParsing {
    /// Token counts from either stream updates or prompt responses must fit without rounding.
    static func tokenCount(_ value: Any?) -> Int? {
        if let string = value as? String {
            guard let count = Int(string.trimmingCharacters(in: .whitespacesAndNewlines)), count >= 0 else { return nil }
            return count
        }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        // NSNumber can clamp a floating 2^63 to Int.max during bridging. Keep
        // integer and high-precision decimal counters out of Double entirely.
        let floating = !(number is NSDecimalNumber) && CFNumberIsFloatType(number as CFNumber)
        let count = floating ? Int(exactly: number.doubleValue) : Int(number.stringValue)
        guard let count, count >= 0 else { return nil }
        return count
    }

    /// Unlike text extraction, this proves that no sibling content was discarded.
    package static func isCompleteTextContent(_ value: Any?) -> Bool {
        if value is String {
            return true
        }
        if let block = value as? [String: Any] {
            return block.count == 2 && block["type"] as? String == "text" && block["text"] is String
        }
        if let blocks = value as? [Any], !blocks.isEmpty {
            return blocks.allSatisfy { block in
                guard let text = block as? [String: Any] else { return false }
                return text.count == 2 && text["type"] as? String == "text" && text["text"] is String
            }
        }
        return false
    }

    package static func extractContentText(from value: Any?) -> String? {
        guard let value else { return nil }
        if let dict = value as? [String: Any] {
            let type = (dict["type"] as? String)?.lowercased()
            if type == "text", let text = dict["text"] as? String {
                return text
            }
            if let nested = dict["content"] {
                return extractContentText(from: nested)
            }
            if let nested = dict["output"] {
                return extractContentText(from: nested)
            }
        }
        if let array = value as? [Any] {
            let parts = array.compactMap { extractContentText(from: $0) }
            let joined = parts.joined()
            return joined.isEmpty ? nil : joined
        }
        if let text = value as? String {
            return text
        }
        return nil
    }

    private static let antigravityPrefix = "mcp_\(RepoPromptMCPServerConfiguration.defaultServerName)_"

    package static func normalizedToolName(
        from payload: [String: Any], toolNames: ACPToolNameResolution, providerID: ACPProviderID? = nil
    ) -> String {
        func normalizeMachineName(_ rawName: String) -> String {
            // Validate the entire suffix so a longer server name cannot claim a known tool.
            if providerID == .antigravity, rawName.hasPrefix(antigravityPrefix) {
                let qualifiedName = explicitRepoPromptToolName(String(rawName.dropFirst(antigravityPrefix.count)))
                if let resolved = explicitRepoPromptToolName(from: qualifiedName, toolNames: toolNames) {
                    return resolved
                }
            }
            return explicitRepoPromptToolName(from: rawName, toolNames: toolNames) ?? rawName
        }

        if let repoPromptToolName = repoPromptToolName(from: payload, toolNames: toolNames) {
            return repoPromptToolName
        }
        if let stableIdentifier = firstMachineIdentifier(
            in: payload,
            keys: ["toolName", "name", "tool"]
        ) {
            return normalizeMachineName(stableIdentifier)
        }
        if let title = firstString(in: payload, keys: ["title"])?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty,
           isMachineIdentifier(title)
        {
            return normalizeMachineName(title)
        }
        if let stableKind = firstMachineIdentifier(in: payload, keys: ["toolKind", "kind"]) {
            return explicitRepoPromptToolName(from: stableKind, toolNames: toolNames) ?? stableKind
        }
        if let title = firstString(in: payload, keys: ["title"])?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty
        {
            return title
        }
        return "tool"
    }

    package static func repoPromptToolName(from payload: [String: Any], toolNames: ACPToolNameResolution) -> String? {
        guard let rawTitle = firstString(in: payload, keys: ["title"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTitle.isEmpty
        else {
            return nil
        }

        if let parenthesized = repoPromptToolNameFromParenthesizedServerTitle(rawTitle, toolNames: toolNames) {
            return parenthesized
        }
        if let prefixed = repoPromptToolNameFromPrefixedTitle(rawTitle, toolNames: toolNames) {
            return prefixed
        }
        return nil
    }

    private static func repoPromptToolNameFromParenthesizedServerTitle(_ rawTitle: String, toolNames: ACPToolNameResolution) -> String? {
        guard let match = rawTitle.wholeMatch(of: /^([A-Za-z0-9_.:\/-]+)\s+\((.+)\)$/) else {
            return nil
        }

        let toolName = String(match.1)
        let serverName = String(match.2)
        guard toolNames.isRepoPromptServerIdentifier(serverName),
              let canonicalToolName = toolNames.canonicalRepoPromptToolName(toolName)
        else {
            return nil
        }
        return explicitRepoPromptToolName(canonicalToolName)
    }

    private static func repoPromptToolNameFromPrefixedTitle(_ rawTitle: String, toolNames: ACPToolNameResolution) -> String? {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        let prefix = "\(RepoPromptMCPServerConfiguration.defaultServerName.lowercased())-"
        guard lowered.hasPrefix(prefix) else { return nil }

        let body = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = body
            .split(separator: ":", maxSplits: 1, omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            + [body]
        for candidate in candidates {
            if let canonicalToolName = toolNames.canonicalRepoPromptToolName(candidate) {
                return explicitRepoPromptToolName(canonicalToolName)
            }
        }
        return nil
    }

    private static func explicitRepoPromptToolName(_ canonicalToolName: String) -> String {
        "mcp__\(RepoPromptMCPServerConfiguration.defaultServerName)__\(canonicalToolName)"
    }

    package static func explicitRepoPromptToolName(from rawName: String, toolNames: ACPToolNameResolution) -> String? {
        guard toolNames.isRepoPromptToolNameWithServerPrefix(rawName),
              let canonicalToolName = toolNames.canonicalRepoPromptToolName(rawName)
        else {
            return nil
        }
        return "mcp__\(RepoPromptMCPServerConfiguration.defaultServerName)__\(canonicalToolName)"
    }

    package static func firstString(in payload: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = payload[key] as? String {
                return value
            }
        }
        return nil
    }

    package static func firstMachineIdentifier(in payload: [String: Any], keys: [String]) -> String? {
        for key in keys {
            guard let value = payload[key] as? String else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isMachineIdentifier(trimmed) else { continue }
            return trimmed
        }
        return nil
    }

    package static func serializeJSON(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let string = value as? String {
            return string
        }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted]),
              let string = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return string
    }

    package static func stableInvocationUUID(namespace: String = "acp-tool", rawValue: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data("\(namespace)|\(rawValue)".utf8)))
        let bytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        return UUID(uuid: bytes)
    }

    private static func isMachineIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return false
        }
        return value.range(of: #"^[A-Za-z0-9_.:\-/]+$"#, options: .regularExpression) != nil
    }
}

package enum ACPDefaultSessionUpdateNormalizer {
    package static func normalize(
        _ payload: [String: Any],
        providerID: ACPProviderID,
        toolNames: ACPToolNameResolution
    ) -> [NormalizedAgentRuntimeEvent] {
        guard let sessionUpdate = (payload["sessionUpdate"] as? String)?.lowercased() else {
            return providerID == .devin ? [.stream(RepoPromptDomainRuntime.AIStreamResult(type: "event", text: nil))] : []
        }

        switch sessionUpdate {
        case "agent_message_chunk":
            guard let text = ACPRuntimeEventParsing.extractContentText(from: payload["content"]), !text.isEmpty else { return [] }
            let messageID = ACPRuntimeEventParsing.firstString(in: payload, keys: ["messageId", "messageID"])?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return [.stream(RepoPromptDomainRuntime.AIStreamResult(type: "content", text: text, contentMessageID: messageID?.isEmpty == false ? messageID : nil))]
        case "agent_thought_chunk":
            guard let text = ACPRuntimeEventParsing.extractContentText(from: payload["content"]), !text.isEmpty else { return [] }
            return [.stream(RepoPromptDomainRuntime.AIStreamResult(type: "reasoning", text: nil, reasoning: text))]
        case "tool_call", "tool_call_update":
            let toolName = ACPRuntimeEventParsing.normalizedToolName(from: payload, toolNames: toolNames, providerID: providerID)
            return sessionUpdate == "tool_call"
                ? normalizeToolCall(payload, toolName: toolName)
                : normalizeToolCallUpdate(payload, toolName: toolName)
        case "usage_update":
            return normalizeUsageUpdate(payload)
        case "session_info_update":
            if let title = ACPRuntimeEventParsing.firstString(in: payload, keys: ["title"])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !title.isEmpty
            {
                return [.stream(RepoPromptDomainRuntime.AIStreamResult(type: "status", text: title))]
            }
            return []
        case "available_commands_update", "config_option_update":
            return []
        case "plan", "user_message_chunk":
            // No retained exact sent-block proof exists for own echoes (including fragments).
            // Fresh task/echo ambiguity is ordinary; other ACP providers remain byte/timing-identical.
            return providerID == .devin ? [.stream(RepoPromptDomainRuntime.AIStreamResult(type: "event", text: nil))] : []
        default:
            return providerID == .devin ? [.stream(RepoPromptDomainRuntime.AIStreamResult(type: "event", text: nil))] : []
        }
    }

    private static func normalizeToolCall(_ payload: [String: Any], toolName: String) -> [NormalizedAgentRuntimeEvent] {
        let toolCallID = ACPRuntimeEventParsing.firstString(in: payload, keys: ["toolCallId"]) ?? UUID().uuidString
        let argsJSON = ACPRuntimeEventParsing.serializeJSON(payload["rawInput"])
        return [
            .stream(
                RepoPromptDomainRuntime.AIStreamResult(
                    type: "tool_call",
                    text: nil,
                    toolName: toolName,
                    toolArgs: argsJSON,
                    toolInvocationID: ACPRuntimeEventParsing.stableInvocationUUID(rawValue: toolCallID),
                    toolArgsJSON: argsJSON
                )
            )
        ]
    }

    private static func normalizeToolCallUpdate(_ payload: [String: Any], toolName: String) -> [NormalizedAgentRuntimeEvent] {
        let toolCallID = ACPRuntimeEventParsing.firstString(in: payload, keys: ["toolCallId"]) ?? UUID().uuidString
        let invocationID = ACPRuntimeEventParsing.stableInvocationUUID(rawValue: toolCallID)
        let status = ACPRuntimeEventParsing.firstString(in: payload, keys: ["status"])?.lowercased()
        let argsJSON = ACPRuntimeEventParsing.serializeJSON(payload["rawInput"])
        let outputJSON = ACPRuntimeEventParsing.serializeJSON(payload["rawOutput"])
            ?? ACPRuntimeEventParsing.serializeJSON(payload["content"])
            ?? ACPRuntimeEventParsing.extractContentText(from: payload["content"])
        let title = ACPRuntimeEventParsing.firstString(in: payload, keys: ["title"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let progressText = ACPRuntimeEventParsing.extractContentText(from: payload["content"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let status, status == "completed" || status == "failed" {
            // Some agents (Devin) finish with empty JSON after streaming results in
            // running updates. Agree with retention's empty-output classification so
            // the terminal marker finishes the lifecycle without erasing its content.
            let outputJSON = AgentToolResultPayloadRetention.isThin(outputJSON)
                ? ACPRuntimeEventParsing.serializeJSON(["status": status])
                : outputJSON
            return [
                .stream(
                    RepoPromptDomainRuntime.AIStreamResult(
                        type: "tool_result",
                        text: nil,
                        toolName: toolName,
                        toolArgs: argsJSON,
                        toolOutput: outputJSON,
                        toolInvocationID: invocationID,
                        toolResultJSON: outputJSON,
                        toolArgsJSON: argsJSON,
                        toolIsError: status == "failed"
                    )
                )
            ]
        }

        if let lifecycleStatus = durableLifecycleStatus(from: status) {
            let resultJSON = durableLifecycleResultJSON(
                status: lifecycleStatus,
                title: title,
                progressText: progressText,
                rawContent: payload["content"],
                rawInput: payload["rawInput"]
            )
            return [
                .stream(
                    RepoPromptDomainRuntime.AIStreamResult(
                        type: "tool_result",
                        text: nil,
                        toolName: toolName,
                        toolArgs: argsJSON,
                        toolOutput: resultJSON,
                        toolInvocationID: invocationID,
                        toolResultJSON: resultJSON,
                        toolArgsJSON: argsJSON,
                        toolIsError: false
                    )
                )
            ]
        }

        return []
    }

    static func durableLifecycleStatus(from status: String?) -> String? {
        guard let status = status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !status.isEmpty else { return nil }
        switch status {
        case "in_progress", "inprogress", "in-progress", "running":
            return "running"
        case "pending":
            return "pending"
        default:
            return nil
        }
    }

    private static func durableLifecycleResultJSON(
        status: String,
        title: String?,
        progressText: String?,
        rawContent: Any?,
        rawInput: Any?
    ) -> String {
        var payload: [String: Any] = ["status": status]
        if let title, !title.isEmpty {
            payload["title"] = title
        }
        if let progressText, !progressText.isEmpty {
            payload["progress"] = progressText
        }
        if let rawContent {
            payload["content"] = rawContent
        }
        if let rawInput {
            payload["rawInput"] = rawInput
        }
        return ACPRuntimeEventParsing.serializeJSON(payload) ?? "{\"status\":\"\(status)\"}"
    }

    private static func normalizeUsageUpdate(_ payload: [String: Any]) -> [NormalizedAgentRuntimeEvent] {
        let used = ACPRuntimeEventParsing.tokenCount(payload["used"])
        let size = ACPRuntimeEventParsing.tokenCount(payload["size"])
        let cost = costAmount(from: payload["cost"])
        guard used != nil || size != nil || cost != nil else { return [] }
        return [
            .stream(
                RepoPromptDomainRuntime.AIStreamResult(
                    type: "usage",
                    text: nil,
                    cost: cost,
                    modelContextWindow: size,
                    contextUsedTokens: used
                )
            )
        ]
    }

    private static func costAmount(from value: Any?) -> Double? {
        if let cost = value as? [String: Any] {
            return doubleValue(cost["amount"])
        }
        return doubleValue(value)
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let double as Double:
            double
        case let int as Int:
            Double(int)
        case let number as NSNumber:
            number.doubleValue
        case let string as String:
            Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            nil
        }
    }
}
