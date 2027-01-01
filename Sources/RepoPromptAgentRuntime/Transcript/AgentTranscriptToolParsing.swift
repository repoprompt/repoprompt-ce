import CryptoKit
import Foundation
import os
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package enum ToolRawJSON {
    private static let explicitEnvelopeKeys = [
        "Ok",
        "ok",
        "Err",
        "err",
        "structuredContent",
        "structured_content",
        "structuredResult",
        "structured_result",
        "toolResult",
        "tool_result"
    ]

    private static let explicitContentEnvelopeKeys = [
        "json",
        "structuredContent",
        "structured_content"
    ]

    package static func object(from raw: String?) -> [String: Any]? {
        guard let data = ToolJSON.data(from: raw),
              let json = try? JSONSerialization.jsonObject(with: data)
        else {
            return nil
        }
        if let unwrapped = explicitlyUnwrappedObject(from: json) {
            return unwrapped
        }
        return json as? [String: Any]
    }

    private static func explicitlyUnwrappedObject(from value: Any, depth: Int = 0) -> [String: Any]? {
        guard depth < 4 else { return nil }
        if let object = value as? [String: Any] {
            for key in explicitEnvelopeKeys {
                guard let nested = object[key] else { continue }
                if let unwrapped = explicitlyUnwrappedObject(from: nested, depth: depth + 1) {
                    return unwrapped
                }
                if let nestedObject = nested as? [String: Any] {
                    return nestedObject
                }
            }
            if let content = object["content"] as? [Any] {
                for element in content {
                    guard let block = element as? [String: Any] else { continue }
                    for key in explicitContentEnvelopeKeys {
                        guard let nested = block[key] else { continue }
                        if let unwrapped = explicitlyUnwrappedObject(from: nested, depth: depth + 1) {
                            return unwrapped
                        }
                        if let nestedObject = nested as? [String: Any] {
                            return nestedObject
                        }
                    }
                }
            }
        } else if let array = value as? [Any] {
            for element in array {
                if let unwrapped = explicitlyUnwrappedObject(from: element, depth: depth + 1) {
                    return unwrapped
                }
            }
        }
        return nil
    }

    package static func string(_ object: [String: Any], key: String) -> String? {
        if let value = object[key] as? String {
            return value
        }
        if let number = object[key] as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    package static func bool(_ object: [String: Any], key: String) -> Bool? {
        if let value = object[key] as? Bool {
            return value
        }
        if let number = object[key] as? NSNumber {
            return number.boolValue
        }
        return nil
    }

    package static func int(_ object: [String: Any], key: String) -> Int? {
        if let value = object[key] as? Int {
            return value
        }
        if let number = object[key] as? NSNumber {
            return number.intValue
        }
        if let string = object[key] as? String {
            return Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }
}

package enum AgentTranscriptToolStatusSemantics {
    package static func mergePrecedence(_ status: AgentTranscriptToolStatus) -> Int {
        switch status {
        case .pending:
            0
        case .running:
            1
        case .unknown:
            2
        case .success:
            3
        case .warning:
            4
        case .failed:
            5
        case .cancelled:
            6
        }
    }

    private static let runningStatusWords: Set<String> = ["running", "in_progress", "inprogress", "in-progress", "pending"]
    private static let terminalStatusWords: Set<String> = [
        "completed", "complete", "success", "succeeded", "ok", "failed", "failure", "error",
        "cancelled", "canceled", "terminated", "stopped", "done", "exited", "finished",
        "timeout", "timed_out", "killed", "interrupted"
    ]

    package static func isBackgroundOracleResult(_ object: [String: Any]?) -> Bool {
        guard let object else { return false }
        if let code = object["code"] as? String, code.hasPrefix("oracle_background_") {
            return true
        }
        if object["scope"] as? String == "current_process", object["turns"] is [Any] {
            return true
        }
        guard let turn = object["oracle_turn_id"] as? String, let turnID = UUID(uuidString: turn) else { return false }
        if let group = object["oracle_group_id"] as? String { return UUID(uuidString: group) != nil }
        guard let chat = object["chat_id"] as? String else { return false }
        return UUID(uuidString: chat) != nil && OracleBackgroundContract.isStandaloneTurnID(turnID)
    }

    package static func normalizedStatusWord(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty
        else {
            return nil
        }
        switch raw {
        case "ok", "success", "succeeded", "complete", "completed", "done", "exited", "finished":
            return "success"
        case "partial", "warning", "warn", "limited":
            return "warning"
        case "error", "failed", "failure", "rejected", "denied", "timeout", "timed_out", "killed":
            return "failed"
        case "cancelled", "canceled", "terminated", "stopped", "interrupted":
            return "cancelled"
        case "pending":
            return "pending"
        case "running", "in_progress", "inprogress", "in-progress":
            return "running"
        default:
            return raw
        }
    }

    package static func transcriptStatus(fromNormalizedStatusWord word: String?) -> AgentTranscriptToolStatus {
        switch word {
        case "pending":
            .pending
        case "running":
            .running
        case "success":
            .success
        case "warning":
            .warning
        case "failed":
            .failed
        case "cancelled":
            .cancelled
        default:
            .unknown
        }
    }

    package static func persistedStatusWord(from status: AgentTranscriptToolStatus) -> String {
        switch status {
        case .pending:
            "pending"
        case .running:
            "running"
        case .success:
            "success"
        case .warning:
            "warning"
        case .failed:
            "failed"
        case .cancelled:
            "cancelled"
        case .unknown:
            "unknown"
        }
    }

    package static func isRunningStatusWord(_ raw: String?) -> Bool {
        guard let normalized = normalizedStatusWord(raw) else { return false }
        return runningStatusWords.contains(normalized)
    }

    package static func isTerminalStatusWord(_ raw: String?) -> Bool {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return false
        }
        return terminalStatusWords.contains(raw) || terminalStatusWords.contains(normalizedStatusWord(raw) ?? "")
    }

    package static func normalizedCommandExecutionStatusOverride(from object: [String: Any]?) -> String? {
        guard let object else { return nil }
        let typeWord = ToolRawJSON.string(object, key: "type")?.lowercased() ?? ""
        let processID = ToolRawJSON.string(object, key: "processId")
            ?? ToolRawJSON.string(object, key: "process_id")
        let hasCommandHints = typeWord.contains("command")
            || processID != nil
            || ToolRawJSON.string(object, key: "command") != nil
            || ToolRawJSON.string(object, key: "cmd") != nil
        guard hasCommandHints else { return nil }

        let hasCompletionTimingHint = BashToolResultParser.hasCommandCompletionTimingHint(object)
        let exitCode = ToolRawJSON.int(object, key: "exitCode")
            ?? ToolRawJSON.int(object, key: "exit_code")
            ?? ToolRawJSON.int(object, key: "code")
        let statusWord = normalizedStatusWord(ToolRawJSON.string(object, key: "status"))

        if statusWord == "running" {
            return "running"
        }
        if let statusWord, isTerminalStatusWord(statusWord), hasCompletionTimingHint {
            return statusWord
        }
        if let exitCode, exitCode < 0, processID?.isEmpty == false {
            if hasCompletionTimingHint {
                if let statusWord, isTerminalStatusWord(statusWord) {
                    return statusWord
                }
                return "failed"
            }
            return "running"
        }
        if statusWord == nil, exitCode == nil, processID?.isEmpty == false {
            return "running"
        }
        if let statusWord, isTerminalStatusWord(statusWord) {
            return statusWord
        }
        return nil
    }

    package static func normalizedBashStatusWord(
        metadata: BashToolResultParser.Metadata,
        rawObject: [String: Any]?
    ) -> String? {
        if metadata.isRunning {
            return "running"
        }
        if let statusWord = normalizedStatusWord(metadata.statusWord) {
            return statusWord
        }
        if let override = normalizedCommandExecutionStatusOverride(from: rawObject) {
            return override
        }
        return nil
    }
}

/// Exact UTF-8 content key that avoids Swift's Unicode-normalized `String.hash(into:)`
/// (`_StringGutsSlice._normalizedHash`) on multi-100KB bash/tool payloads.
private struct RawUTF8CacheKey: Hashable {
    let value: String

    static func trimmed(from raw: String?) -> RawUTF8CacheKey? {
        guard let raw, !raw.isEmpty else { return nil }
        let trimmed = fastTrimmed(raw)
        guard !trimmed.isEmpty else { return nil }
        return RawUTF8CacheKey(value: trimmed)
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (0x09 ... 0x0D).contains(byte)
    }

    private static func fastTrimmed(_ raw: String) -> String {
        let utf8 = raw.utf8
        guard let first = utf8.first, let last = utf8.last else { return raw }
        if first < 0x80, last < 0x80, !isASCIIWhitespace(first), !isASCIIWhitespace(last) {
            return raw
        }
        if first >= 0x80 || last >= 0x80 {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var start = utf8.startIndex
        while start < utf8.endIndex {
            let byte = utf8[start]
            if byte >= 0x80 { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
            if !isASCIIWhitespace(byte) { break }
            start = utf8.index(after: start)
        }
        guard start < utf8.endIndex else { return "" }
        var end = utf8.endIndex
        while end > start {
            let prev = utf8.index(before: end)
            let byte = utf8[prev]
            if byte >= 0x80 { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
            if !isASCIIWhitespace(byte) { break }
            end = prev
        }
        if start == utf8.startIndex, end == utf8.endIndex {
            return raw
        }
        return String(raw[start ..< end])
    }

    static func == (lhs: RawUTF8CacheKey, rhs: RawUTF8CacheKey) -> Bool {
        let lhsCount = lhs.value.utf8.count
        guard lhsCount == rhs.value.utf8.count else { return false }
        guard lhsCount > 0 else { return true }
        if let fastEqual = lhs.value.utf8.withContiguousStorageIfAvailable({ lb -> Bool? in
            rhs.value.utf8.withContiguousStorageIfAvailable { rb -> Bool in
                guard lb.count == rb.count else { return false }
                guard let lBase = lb.baseAddress, let rBase = rb.baseAddress else { return lb.isEmpty }
                if lBase == rBase { return true }
                return memcmp(lBase, rBase, lb.count) == 0
            }
        }), let equal = fastEqual {
            return equal
        }
        return lhs.value.utf8.elementsEqual(rhs.value.utf8)
    }

    func hash(into hasher: inout Hasher) {
        var copy = value
        copy.withUTF8 { buffer in
            let count = buffer.count
            hasher.combine(count)
            guard count > 0, let base = buffer.baseAddress else { return }
            if count <= 4096 {
                hasher.combine(bytes: UnsafeRawBufferPointer(start: base, count: count))
            } else {
                // O(1) bounded sample hash for oversized payloads; `==` verifies exact bytes.
                let window = 1024
                let mid = (count - window) / 2
                hasher.combine(bytes: UnsafeRawBufferPointer(start: base, count: window))
                hasher.combine(bytes: UnsafeRawBufferPointer(start: base.advanced(by: mid), count: window))
                hasher.combine(bytes: UnsafeRawBufferPointer(start: base.advanced(by: count - window), count: window))
            }
        }
    }
}

package enum BashToolResultParser {
    package struct Metadata: Equatable {
        package let isRunning: Bool
        package let statusWord: String?
        package let exitCode: Int?
        package let processID: String?
        package let isSummaryOnly: Bool

        package init(
            isRunning: Bool,
            statusWord: String?,
            exitCode: Int?,
            processID: String?,
            isSummaryOnly: Bool
        ) {
            self.isRunning = isRunning
            self.statusWord = statusWord
            self.exitCode = exitCode
            self.processID = processID
            self.isSummaryOnly = isSummaryOnly
        }
    }

    package struct ParsedResult: Equatable {
        package let isRunning: Bool
        package let command: String?
        package let statusWord: String?
        package let exitCode: Int?
        package let output: String?
        package let processID: String?
        package let isSummaryOnly: Bool

        package init(
            isRunning: Bool,
            command: String?,
            statusWord: String?,
            exitCode: Int?,
            output: String?,
            processID: String?,
            isSummaryOnly: Bool
        ) {
            self.isRunning = isRunning
            self.command = command
            self.statusWord = statusWord
            self.exitCode = exitCode
            self.output = output
            self.processID = processID
            self.isSummaryOnly = isSummaryOnly
        }
    }

    private struct Analysis {
        let object: [String: Any]?
        let metadata: Metadata
        let rawFallbackOutput: String?
    }

    private struct ParsedCacheKey: Hashable {
        let raw: RawUTF8CacheKey
        let argsJSON: RawUTF8CacheKey
    }

    private enum CacheEntry<Value: Sendable> {
        case value(Value)
        case missing
    }

    private final class Cache: Sendable {
        /// Per-pass lookups still deduplicate large logs. Keep them out of process-wide storage.
        private static let maxEntryBytes = 128 * 1024

        private struct Storage {
            var metadataByRaw: [RawUTF8CacheKey: CacheEntry<Metadata>] = [:]
            var parsedByKey: [ParsedCacheKey: CacheEntry<ParsedResult>] = [:]
        }

        private let storage = OSAllocatedUnfairLock(initialState: Storage())

        func metadata(raw: String, compute: () -> Metadata) -> Metadata {
            guard raw.utf8.count <= Self.maxEntryBytes else { return compute() }
            let key = RawUTF8CacheKey(value: raw)
            if let cached = storage.withLock({ $0.metadataByRaw[key] }) {
                switch cached {
                case let .value(value):
                    return value
                case .missing:
                    return compute()
                }
            }

            let value = compute()

            storage.withLock { state in
                if state.metadataByRaw.count > 255 {
                    state.metadataByRaw.removeAll(keepingCapacity: true)
                }
                state.metadataByRaw[key] = .value(value)
            }
            return value
        }

        func parsed(raw: String, argsJSON: String, compute: () -> ParsedResult) -> ParsedResult {
            guard raw.utf8.count + argsJSON.utf8.count <= Self.maxEntryBytes else { return compute() }
            let key = ParsedCacheKey(raw: RawUTF8CacheKey(value: raw), argsJSON: RawUTF8CacheKey(value: argsJSON))
            if let cached = storage.withLock({ $0.parsedByKey[key] }) {
                switch cached {
                case let .value(value):
                    return value
                case .missing:
                    return compute()
                }
            }

            let value = compute()

            storage.withLock { state in
                if state.parsedByKey.count > 255 {
                    state.parsedByKey.removeAll(keepingCapacity: true)
                }
                state.parsedByKey[key] = .value(value)
            }
            return value
        }
    }

    private static let cache = Cache()
    private static let commandKeys: [String] = [
        "command", "cmd", "input", "text", "value", "argv", "args",
        "commandLine", "command_line", "cmdline", "cmd_line", "parsedCommand", "parsed_command",
        "parsedCmd", "parsed_cmd"
    ]
    private static let shellCommandWrapperRegex = try! NSRegularExpression(
        pattern: #"^(?:\/\S+\/)?(?:bash|zsh|sh|fish)(?:\.exe)?\s+-lc\s+(?:(['"])([\s\S]+)\1|([\s\S]+))$"#
    )
    private static let leadingDirectoryCommandRegex = try! NSRegularExpression(
        pattern: #"^\s*cd\s+[^&;]+(?:\s*&&\s*|\s*;\s*)([\s\S]+)$"#,
        options: [.caseInsensitive]
    )
    private static let plainTextRunningSessionIDRegex = try! NSRegularExpression(
        pattern: #"process\s+running\s+with\s+session\s+id\s+([0-9]+)"#,
        options: [.caseInsensitive]
    )
    private static let plainTextExitCodeRegex = try! NSRegularExpression(
        pattern: #"process\s+completed\s+with\s+exit\s+code\s+(-?[0-9]+)"#,
        options: [.caseInsensitive]
    )
    private static let jsonStatusRegex = try! NSRegularExpression(
        pattern: #"[\"']status[\"']\s*:\s*[\"']([^\"']+)[\"']"#,
        options: [.caseInsensitive]
    )
    private static let jsonProcessIDRegex = try! NSRegularExpression(
        pattern: #"[\"']process_?id[\"']\s*:\s*[\"']?([^\"',}\s]+)"#,
        options: [.caseInsensitive]
    )
    private static let jsonExitCodeRegex = try! NSRegularExpression(
        pattern: #"[\"'](?:exitCode|exit_code|code)[\"']\s*:\s*(-?[0-9]+)"#,
        options: [.caseInsensitive]
    )
    private static let jsonDurationRegex = try! NSRegularExpression(
        pattern: #"[\"'](?:durationMs|duration_ms|duration)[\"']\s*:"#,
        options: [.caseInsensitive]
    )
    private static let jsonSuccessFlagRegex = try! NSRegularExpression(
        pattern: #"[\"'](?:success|ok)[\"']\s*:\s*true"#,
        options: [.caseInsensitive]
    )
    private static let jsonErrorTextRegex = try! NSRegularExpression(
        pattern: #"[\"']error[\"']\s*:\s*[\"'][^\"']+[\"']"#,
        options: [.caseInsensitive]
    )
    private static let livenessScanCharacterLimit = 32768

    package static func parseMetadata(raw: String?) -> Metadata {
        parseMetadata(raw: raw, context: nil)
    }

    package static func parseMetadata(raw: String?, context: AgentToolResultProcessingContext?) -> Metadata {
        guard let trimmed = RawUTF8CacheKey.trimmed(from: raw)?.value else {
            return Metadata(isRunning: false, statusWord: nil, exitCode: nil, processID: nil, isSummaryOnly: false)
        }
        if let context {
            return context.bashMetadata(raw: trimmed) {
                cache.metadata(raw: trimmed) {
                    parseLivenessMetadata(raw: trimmed)
                }
            }
        }
        return cache.metadata(raw: trimmed) {
            parseLivenessMetadata(raw: trimmed)
        }
    }

    package static func parseLivenessMetadata(raw: String?) -> Metadata {
        guard let trimmed = RawUTF8CacheKey.trimmed(from: raw)?.value else {
            return Metadata(isRunning: false, statusWord: nil, exitCode: nil, processID: nil, isSummaryOnly: false)
        }
        let scanText = livenessScanText(from: trimmed)
        let plainTextHint = plainTextCommandExecutionHint(raw: scanText)
        let capturedStatusWord = captureFirstGroup(in: scanText, regex: jsonStatusRegex, group: 1)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let statusWord = capturedStatusWord ?? plainTextHint.statusWord
        let capturedExitCode = captureFirstGroup(in: scanText, regex: jsonExitCodeRegex, group: 1).flatMap(Int.init)
        let exitCode = capturedExitCode ?? plainTextHint.exitCode
        let processID = captureFirstGroup(in: scanText, regex: jsonProcessIDRegex, group: 1) ?? plainTextHint.processID
        let scanRange = NSRange(scanText.startIndex ..< scanText.endIndex, in: scanText)
        let hasDurationHint = jsonDurationRegex.firstMatch(
            in: scanText,
            options: [],
            range: scanRange
        ) != nil
        let hasSuccessFlag = jsonSuccessFlagRegex.firstMatch(in: scanText, options: [], range: scanRange) != nil
        let hasErrorText = jsonErrorTextRegex.firstMatch(in: scanText, options: [], range: scanRange) != nil
        let isSummaryOnly = scanText.range(of: #""summary_only"\s*:\s*true"#, options: [.regularExpression, .caseInsensitive]) != nil
            || scanText.range(of: #""summaryOnly"\s*:\s*true"#, options: [.regularExpression, .caseInsensitive]) != nil
        let isRunning: Bool = {
            if plainTextHint.isRunning {
                return true
            }
            if AgentTranscriptToolStatusSemantics.isRunningStatusWord(statusWord) {
                return true
            }
            if hasSuccessFlag || hasErrorText {
                return false
            }
            if let exitCode, exitCode >= 0 {
                return false
            }
            if let statusWord, AgentTranscriptToolStatusSemantics.isTerminalStatusWord(statusWord) {
                if exitCode != nil, exitCode ?? 0 < 0, processID?.isEmpty == false, !hasDurationHint {
                    return true
                }
                return false
            }
            if exitCode != nil {
                return false
            }
            return processID?.isEmpty == false
        }()
        return Metadata(
            isRunning: isRunning,
            statusWord: statusWord,
            exitCode: exitCode,
            processID: processID,
            isSummaryOnly: isSummaryOnly
        )
    }

    private static func livenessScanText(from raw: String) -> String {
        let limit = livenessScanCharacterLimit
        guard raw.count > limit * 2 else { return raw }
        return String(raw.prefix(limit)) + "\n" + String(raw.suffix(limit))
    }

    package static func parse(raw: String?, argsJSON: String?) -> ParsedResult {
        parse(raw: raw, argsJSON: argsJSON, context: nil)
    }

    package static func parse(raw: String?, argsJSON: String?, context: AgentToolResultProcessingContext?) -> ParsedResult {
        let rawValue = raw ?? ""
        let normalizedRaw = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArgs = argsJSON?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if normalizedRaw.isEmpty {
            return ParsedResult(
                isRunning: false,
                command: command(from: trimmedArgs).map(cleanCommandText),
                statusWord: nil,
                exitCode: nil,
                output: nil,
                processID: nil,
                isSummaryOnly: false
            )
        }
        return cache.parsed(raw: rawValue, argsJSON: trimmedArgs) {
            let analysis = analyze(raw: rawValue)
            let metadata = analysis.metadata
            if let object = analysis.object {
                let commandText = command(from: object) ?? command(from: trimmedArgs)
                return ParsedResult(
                    isRunning: metadata.isRunning,
                    command: commandText.map(cleanCommandText),
                    statusWord: metadata.statusWord,
                    exitCode: metadata.exitCode,
                    output: outputText(from: object),
                    processID: metadata.processID,
                    isSummaryOnly: metadata.isSummaryOnly
                )
            }

            return ParsedResult(
                isRunning: metadata.isRunning,
                command: command(from: trimmedArgs).map(cleanCommandText),
                statusWord: metadata.statusWord,
                exitCode: metadata.exitCode,
                output: analysis.rawFallbackOutput,
                processID: metadata.processID,
                isSummaryOnly: metadata.isSummaryOnly
            )
        }
    }

    package static func command(from rawJSON: String?) -> String? {
        guard let rawJSON else { return nil }
        let trimmed = rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data, options: [])
        {
            return command(fromAny: json)
        }
        return trimmed
    }

    package static func resultJSON(
        statusWord: String,
        command: String?,
        processID: String?,
        output: String?,
        exitCode: Int?,
        summaryOnly: Bool = false
    ) -> String {
        var object: [String: Any] = [
            "type": "commandExecution",
            "status": statusWord
        ]
        if let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            object["command"] = command
        }
        if let processID, !processID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            object["processId"] = processID
        }
        if let output, !output.isEmpty {
            object["aggregatedOutput"] = output
        }
        if let exitCode {
            object["exitCode"] = exitCode
        }
        if summaryOnly {
            object["summary_only"] = true
        }
        if let data = try? JSONSerialization.data(withJSONObject: object, options: []),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return #"{\"type\":\"commandExecution\",\"status\":\"\#(statusWord)\"}"#
    }

    package static func hasCommandCompletionTimingHint(_ object: [String: Any]) -> Bool {
        if ToolRawJSON.int(object, key: "durationMs") != nil
            || ToolRawJSON.int(object, key: "duration_ms") != nil
        {
            return true
        }
        if object["duration"] != nil {
            return true
        }
        return false
    }

    private static func analyze(raw: String) -> Analysis {
        if let object = ToolRawJSON.object(from: raw) {
            let statusWord = ToolRawJSON.string(object, key: "status")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let exitCode = commandExitCode(from: object)
            let hasNegativeExitCode = (exitCode != nil && (exitCode ?? 0) < 0)
            let hasTerminalExitCode = (exitCode != nil && (exitCode ?? 0) >= 0)
            let isCommandLike = isCommandType(object) || hasAnyCommandValue(object)
            let processID = commandProcessID(from: object)
            let hasCompletionTimingHint = hasCommandCompletionTimingHint(object)
            let hasSuccessFlag = ToolRawJSON.bool(object, key: "success") == true
                || ToolRawJSON.bool(object, key: "ok") == true
            let hasErrorText = ToolRawJSON.string(object, key: "error")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false

            let isRunning = if AgentTranscriptToolStatusSemantics.isRunningStatusWord(statusWord) {
                true
            } else if hasTerminalExitCode {
                false
            } else if hasSuccessFlag || hasErrorText {
                false
            } else if AgentTranscriptToolStatusSemantics.isTerminalStatusWord(statusWord) {
                if hasNegativeExitCode,
                   isCommandLike,
                   processID != nil,
                   !hasCompletionTimingHint
                {
                    true
                } else {
                    false
                }
            } else if isCommandLike, processID != nil {
                true
            } else if isCommandLike {
                false
            } else {
                false
            }

            let isSummaryOnly = ToolRawJSON.bool(object, key: "summary_only") == true
                || ToolRawJSON.bool(object, key: "summaryOnly") == true
            return Analysis(
                object: object,
                metadata: Metadata(
                    isRunning: isRunning,
                    statusWord: statusWord,
                    exitCode: exitCode,
                    processID: processID,
                    isSummaryOnly: isSummaryOnly
                ),
                rawFallbackOutput: nil
            )
        }

        let outputFallback = raw.isEmpty ? nil : raw
        let plainTextHint = plainTextCommandExecutionHint(raw: raw)

        return Analysis(
            object: nil,
            metadata: Metadata(
                isRunning: plainTextHint.isRunning,
                statusWord: plainTextHint.statusWord,
                exitCode: plainTextHint.exitCode,
                processID: plainTextHint.processID,
                isSummaryOnly: false
            ),
            rawFallbackOutput: outputFallback
        )
    }

    private static func isCommandType(_ object: [String: Any]) -> Bool {
        let type = ToolRawJSON.string(object, key: "type")?.lowercased() ?? ""
        return type.contains("command")
    }

    private static func hasAnyCommandValue(_ object: [String: Any]) -> Bool {
        for key in commandKeys {
            if let value = stringValue(object, key: key),
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return true
            }
        }
        return false
    }

    private static func commandExitCode(from object: [String: Any]) -> Int? {
        ToolRawJSON.int(object, key: "exitCode")
            ?? ToolRawJSON.int(object, key: "exit_code")
            ?? ToolRawJSON.int(object, key: "code")
    }

    private static func commandProcessID(from object: [String: Any]) -> String? {
        stringValue(object, key: "processId")
            ?? stringValue(object, key: "process_id")
    }

    private static func command(from object: [String: Any]) -> String? {
        for key in commandKeys {
            if let command = stringValue(object, key: key),
               !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return command
            }
        }
        if let invocation = object["invocation"] as? [String: Any],
           let nested = command(from: invocation)
        {
            return nested
        }
        if let arguments = object["arguments"],
           let nested = command(fromAny: arguments)
        {
            return nested
        }
        if let payload = object["payload"] as? [String: Any],
           let nested = command(from: payload)
        {
            return nested
        }
        return nil
    }

    private static func command(fromAny value: Any) -> String? {
        if let object = value as? [String: Any] {
            return command(from: object)
        }
        if let array = value as? [Any] {
            return AgentToolResultProcessingContext.joinedStringArrayValue(from: array)
        }
        return AgentToolResultProcessingContext.scalarCommandText(from: value, parseNested: command(fromAny:))
    }

    private static func outputText(from object: [String: Any]) -> String? {
        for key in [
            "delta",
            "outputDelta",
            "output_delta",
            "aggregatedOutput",
            "aggregated_output",
            "formattedOutput",
            "formatted_output",
            "recentOutput",
            "recent_output",
            "combinedOutput",
            "combined_output",
            "output",
            "stdout",
            "stderr",
            "text",
            "message",
            "content",
            "result",
            "log",
            "logs"
        ] {
            if let value = stringValue(object, key: key) {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private static func stringValue(_ object: [String: Any], key: String) -> String? {
        if let value = AgentToolResultProcessingContext.stringValue(object, keys: [key]) {
            return value
        }
        // This output parser intentionally accepts only strings within arrays.
        if let array = object[key] as? [Any] {
            let parts = array
                .compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }
        return nil
    }

    private static func cleanCommandText(_ raw: String) -> String {
        var command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return command }

        if let unwrapped = captureFirstGroup(in: command, regex: shellCommandWrapperRegex, group: 2)
            ?? captureFirstGroup(in: command, regex: shellCommandWrapperRegex, group: 3)
        {
            command = unwrapped.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let stripped = captureFirstGroup(
            in: command,
            regex: leadingDirectoryCommandRegex,
            group: 1
        ) {
            command = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return command
    }

    private static func plainTextCommandExecutionHint(
        raw: String?
    ) -> (isRunning: Bool, statusWord: String?, exitCode: Int?, processID: String?) {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return (false, nil, nil, nil)
        }
        let lowered = raw.lowercased()

        if let sessionID = captureFirstGroup(
            in: raw,
            regex: plainTextRunningSessionIDRegex,
            group: 1
        ) {
            return (true, "running", nil, "session:\(sessionID)")
        }
        if lowered.contains("process running with session id")
            || lowered.contains(#""status":"running""#)
            || lowered.contains(#""status": "running""#)
        {
            return (true, "running", nil, nil)
        }
        if let exitCodeText = captureFirstGroup(
            in: raw,
            regex: plainTextExitCodeRegex,
            group: 1
        ),
            let exitCode = Int(exitCodeText)
        {
            return (false, exitCode == 0 ? "completed" : "failed", exitCode, nil)
        }
        if lowered.contains("stdin is closed for this session") {
            return (false, "failed", nil, nil)
        }
        return (false, nil, nil, nil)
    }

    private static func captureFirstGroup(
        in text: String,
        regex: NSRegularExpression,
        group: Int
    ) -> String? {
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        guard match.numberOfRanges > group else { return nil }
        let groupRange = match.range(at: group)
        guard groupRange.location != NSNotFound,
              let swiftRange = Range(groupRange, in: text)
        else { return nil }
        let captured = String(text[swiftRange])
        return captured.isEmpty ? nil : captured
    }
}

package final class AgentToolResultProcessingContext: @unchecked Sendable {
    package static func scalarCommandText(from value: Any, parseNested: (Any) -> String?) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.hasPrefix("\""),
               let data = trimmed.data(using: .utf8),
               let nested = try? JSONSerialization.jsonObject(with: data, options: []),
               let nestedCommand = parseNested(nested)
            {
                return nestedCommand
            }
            if let unquoted = unquotedCommandText(trimmed) {
                return unquoted
            }
            return trimmed
        }
        if let number = value as? NSNumber {
            let text = number.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        return nil
    }

    package static func unquotedCommandText(_ raw: String) -> String? {
        guard raw.count >= 2 else { return nil }
        guard let first = raw.first, let last = raw.last, first == last, first == "\"" || first == "'" else {
            return nil
        }
        let inner = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        return inner.isEmpty ? nil : inner
    }

    package static func joinedStringArrayValue(from value: Any) -> String? {
        guard let array = value as? [Any] else { return nil }
        let parts = array.compactMap { element -> String? in
            if let string = element as? String {
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if let number = element as? NSNumber {
                let trimmed = number.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    package static func toolResultObject(from raw: String?) -> [String: Any]? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data),
              let object = json as? [String: Any]
        else {
            return nil
        }
        return object
    }

    package static func stringValue(_ object: [String: Any]?, keys: [String]) -> String? {
        guard let object else { return nil }
        for key in keys {
            if let value = object[key] as? String { return value }
            if let value = object[key] as? NSNumber { return value.stringValue }
        }
        return nil
    }

    package static func boolValue(_ object: [String: Any]?, keys: [String]) -> Bool? {
        guard let object else { return nil }
        for key in keys {
            if let value = object[key] as? Bool { return value }
            if let value = object[key] as? NSNumber { return value.boolValue }
        }
        return nil
    }

    package static func intValue(_ object: [String: Any]?, keys: [String]) -> Int? {
        guard let object else { return nil }
        for key in keys {
            if let value = object[key] as? Int { return value }
            if let value = object[key] as? NSNumber { return value.intValue }
            if let value = object[key] as? String,
               let intValue = Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return intValue
            }
        }
        return nil
    }

    package static let maxCachedJSONEntryCount = 128
    package static let maxCachedJSONBytes = 16384

    package enum JSONCacheValue {
        case parsed([String: Any])
        case missing
    }

    package enum ToolExecutionLookup {
        case hit(AgentTranscriptToolExecution?)
        case miss
    }

    private let lock = NSLock()
    private var jsonObjectByRaw: [RawUTF8CacheKey: JSONCacheValue] = [:]
    private var toolExecutionByItemID: [UUID: AgentTranscriptToolExecution] = [:]
    private var missingToolExecutionItemIDs: Set<UUID> = []
    private var bashMetadataByRaw: [RawUTF8CacheKey: BashToolResultParser.Metadata] = [:]
    private struct ToolNameFacts {
        let normalized: String?
        let pathSignal: String?
    }

    private var toolNameFactsByRaw: [String: ToolNameFacts] = [:]
    /// When false, item-ID-keyed execution lookups always miss and stores are dropped.
    /// Content-addressed caches (JSON parses, bash metadata) are unaffected. Used by
    /// passes that must not let one activity's execution be reused for another activity
    /// that happens to share its item ID.
    private let cachesToolExecutions: Bool
    #if DEBUG || EDIT_FLOW_PERF
        private var metrics: AgentToolResultProcessingMetrics = .zero
    #endif

    package init(cachesToolExecutions: Bool = true) {
        self.cachesToolExecutions = cachesToolExecutions
    }

    package func jsonObject(from raw: String?) -> [String: Any]? {
        guard let key = RawUTF8CacheKey.trimmed(from: raw) else {
            return nil
        }
        let normalizedRaw = key.value
        let byteCount = normalizedRaw.utf8.count
        let cacheableSize = byteCount <= Self.maxCachedJSONBytes
        lock.lock()
        #if DEBUG || EDIT_FLOW_PERF
            metrics.jsonParseAttemptCount += 1
            metrics.jsonParseByteCount += byteCount
        #endif
        if cacheableSize, let cached = jsonObjectByRaw[key] {
            #if DEBUG || EDIT_FLOW_PERF
                metrics.jsonParseCacheHitCount += 1
            #endif
            lock.unlock()
            switch cached {
            case let .parsed(object):
                return object
            case .missing:
                return nil
            }
        }
        #if DEBUG || EDIT_FLOW_PERF
            metrics.jsonParseCacheMissCount += 1
        #endif
        let shouldCache = cacheableSize
            && jsonObjectByRaw.count < Self.maxCachedJSONEntryCount
        lock.unlock()

        guard let data = normalizedRaw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            lock.lock()
            #if DEBUG || EDIT_FLOW_PERF
                metrics.jsonParseFailureCount += 1
            #endif
            if shouldCache {
                jsonObjectByRaw[key] = .missing
            }
            lock.unlock()
            return nil
        }

        lock.lock()
        #if DEBUG || EDIT_FLOW_PERF
            metrics.jsonParseSuccessCount += 1
        #endif
        if shouldCache {
            jsonObjectByRaw[key] = .parsed(json)
        }
        lock.unlock()
        return json
    }

    /// Content-keyed and bounded like the JSON cache; independent of item-ID reuse.
    private func toolNameFacts(_ raw: String?) -> ToolNameFacts? {
        guard let raw else { return nil }
        // Swift String keys equate NFC/NFD spellings. Keep non-ASCII names on
        // the uncached path so normalized names and path signals preserve bytes.
        let cacheable = raw.utf8.count <= 256 && raw.utf8.allSatisfy { $0 < 0x80 }
        if cacheable {
            lock.lock()
            let cached = toolNameFactsByRaw[raw]
            lock.unlock()
            if let cached { return cached }
        }
        let facts = ToolNameFacts(
            normalized: AgentTranscriptToolVisibilityPolicy.normalizedVisibleToolName(raw),
            pathSignal: AgentTranscriptToolVisibilityPolicy.pathSignal(fromPathLikeToolName: raw)
        )
        if cacheable {
            lock.lock()
            if toolNameFactsByRaw.count < 128 { toolNameFactsByRaw[raw] = facts }
            lock.unlock()
        }
        return facts
    }

    package func normalizedToolName(_ raw: String?) -> String? {
        toolNameFacts(raw)?.normalized
    }

    package func pathSignal(fromToolName raw: String?) -> String? {
        toolNameFacts(raw)?.pathSignal
    }

    package func lookupToolExecution(for itemID: UUID) -> ToolExecutionLookup {
        guard cachesToolExecutions else { return .miss }
        lock.lock()
        if let cached = toolExecutionByItemID[itemID] {
            #if DEBUG || EDIT_FLOW_PERF
                metrics.toolExecutionCacheHitCount += 1
            #endif
            lock.unlock()
            return .hit(cached)
        }
        if missingToolExecutionItemIDs.contains(itemID) {
            #if DEBUG || EDIT_FLOW_PERF
                metrics.toolExecutionCacheHitCount += 1
            #endif
            lock.unlock()
            return .hit(nil)
        }
        #if DEBUG || EDIT_FLOW_PERF
            metrics.toolExecutionCacheMissCount += 1
        #endif
        lock.unlock()
        return .miss
    }

    package func storeToolExecution(_ execution: AgentTranscriptToolExecution, for itemID: UUID) {
        guard cachesToolExecutions else { return }
        lock.lock()
        toolExecutionByItemID[itemID] = execution
        missingToolExecutionItemIDs.remove(itemID)
        lock.unlock()
    }

    package func markMissingToolExecution(for itemID: UUID) {
        guard cachesToolExecutions else { return }
        lock.lock()
        missingToolExecutionItemIDs.insert(itemID)
        toolExecutionByItemID.removeValue(forKey: itemID)
        lock.unlock()
    }

    package func bashMetadata(raw: String?, compute: () -> BashToolResultParser.Metadata) -> BashToolResultParser.Metadata {
        guard let key = RawUTF8CacheKey.trimmed(from: raw) else { return compute() }
        lock.lock()
        if let cached = bashMetadataByRaw[key] {
            #if DEBUG || EDIT_FLOW_PERF
                metrics.bashMetadataCacheHitCount += 1
            #endif
            lock.unlock()
            return cached
        }
        #if DEBUG || EDIT_FLOW_PERF
            metrics.bashMetadataCacheMissCount += 1
        #endif
        lock.unlock()

        let value = compute()
        lock.lock()
        if bashMetadataByRaw.count > 255 {
            bashMetadataByRaw.removeAll(keepingCapacity: true)
        }
        bashMetadataByRaw[key] = value
        lock.unlock()
        return value
    }

    package func recordRegexCapture() {
        #if DEBUG || EDIT_FLOW_PERF
            lock.lock()
            metrics.regexCaptureCallCount += 1
            lock.unlock()
        #endif
    }

    package func snapshotMetrics() -> AgentToolResultProcessingMetrics {
        #if DEBUG || EDIT_FLOW_PERF
            lock.lock()
            let snapshot = metrics
            lock.unlock()
            return snapshot
        #else
            return .zero
        #endif
    }
}

struct ClusterSummaryCacheKey: Hashable {
    let rowIDs: [UUID]
    let isComputerUseCompanionRun: Bool
    let narrationUTF8: [UInt8]?
}

final class AgentTranscriptProjectionBuildContext {
    let processingContext: AgentToolResultProcessingContext
    let replyPresentation: Bool
    var isLocalReplyPresentation: Bool {
        replyPresentation
    }

    var replyState: AgentTranscriptReplyClassifier.State = .inactive
    var spanReplyIDs = Set<UUID>()
    var spanReplyIndices: [Int] = []
    var spanConclusionCuts: [(index: Int, block: AgentTranscriptRenderBlock)] = []
    var activityReplyBuckets: [UUID: Int] = [:]
    var activityToolSlots: [UUID: Int] = [:]
    var clusterSummaryByRowIDs: [ClusterSummaryCacheKey: AgentTranscriptClusterSummary] = [:]

    init(processingContext: AgentToolResultProcessingContext = AgentToolResultProcessingContext(), replyPresentation: Bool = false) {
        self.processingContext = processingContext
        self.replyPresentation = replyPresentation
    }
}
