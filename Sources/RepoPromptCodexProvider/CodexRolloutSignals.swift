import Foundation
import RepoPromptAIContracts
import RepoPromptFoundation

/// Stateless parser and payload helpers for persisted Codex rollout signals and command-execution state.
package enum CodexRolloutSignals {
    package static let maxRunningAggregatedOutputCharacters = 24000
    package static let runningOutputTruncationMarker = "\n...(output truncated)...\n"

    // swiftformat:disable:next redundantSendable
    package struct PersistedCommandSignals: Equatable, Sendable {
        package init() {}
        package var runningProcessIDs: Set<String> = []
        package var runningCallIDs: Set<String> = []
        package var terminalProcessIDs: Set<String> = []
        package var terminalCallIDs: Set<String> = []
        package var outputByProcessID: [String: String] = [:]
        package var outputByCallID: [String: String] = [:]
        package var outstandingBlockingNativeToolNameByCallID: [String: String] = [:]
    }

    package static let blockingNativeToolNames: Set<String> = ["wait_agent"]

    package static func commandExecutionRunningUpdate(
        fromToolName toolName: String,
        argsJSON: String?,
        resultJSON: String?,
        isError: Bool?
    ) -> CodexCommandExecutionRunningUpdate? {
        let normalizedToolName = normalizedExternalToolName(toolName)
        if normalizedToolName == "write_stdin" {
            guard let sessionID = writeStdinSessionID(from: argsJSON) else { return nil }
            guard writeStdinResultIndicatesRunning(resultJSON: resultJSON, isError: isError) else { return nil }
            return CodexCommandExecutionRunningUpdate(
                invocationID: nil,
                processID: "session:\(sessionID)",
                appendedOutput: nil,
                sealsAssistantBoundary: writeStdinIsPoll(argsJSON: argsJSON)
            )
        }

        guard normalizedToolName == "bash" else { return nil }
        if commandExecutionResultIndicatesRunning(raw: resultJSON) {
            let processID = commandExecutionProcessID(from: resultJSON)
            let appendedOutput = commandExecutionOutputText(from: resultJSON)
            if processID != nil || appendedOutput?.isEmpty == false {
                return CodexCommandExecutionRunningUpdate(
                    invocationID: nil,
                    processID: processID,
                    appendedOutput: appendedOutput
                )
            }
        }

        guard let resultJSON, let parsed = parseExecCommandRunningOutput(raw: resultJSON) else { return nil }
        return CodexCommandExecutionRunningUpdate(
            invocationID: nil,
            processID: parsed.processID,
            appendedOutput: parsed.output
        )
    }

    package static func loadPersistedCommandSignals(fromRolloutPath path: String) -> PersistedCommandSignals {
        guard let contents = CodexRolloutText.read(atPath: path), !contents.isEmpty else {
            return PersistedCommandSignals()
        }

        var toolNameByCallID: [String: String] = [:]
        var writeStdinSessionIDByCallID: [String: String] = [:]
        var processIDByCallID: [String: String] = [:]
        var signals = PersistedCommandSignals()

        for rawLine in contents.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            guard let data = line.data(using: .utf8),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else {
                continue
            }

            if root["type"] as? String == "session_meta" {
                signals.outstandingBlockingNativeToolNameByCallID.removeAll()
            }

            if let type = root["type"] as? String,
               type == "response_item",
               let payload = root["payload"] as? [String: Any],
               let payloadType = payload["type"] as? String
            {
                switch payloadType {
                case "function_call":
                    guard let callID = dictString(payload, key: "call_id"), !callID.isEmpty else { continue }
                    let normalizedName = normalizedExternalToolName(dictString(payload, key: "name"))
                    if let normalizedName {
                        toolNameByCallID[callID] = normalizedName
                        if blockingNativeToolNames.contains(normalizedName) {
                            signals.outstandingBlockingNativeToolNameByCallID[callID] = normalizedName
                        }
                    }
                    if normalizedName == "write_stdin",
                       let argsJSON = dictString(payload, key: "arguments"),
                       let sessionID = writeStdinSessionID(from: argsJSON)
                    {
                        writeStdinSessionIDByCallID[callID] = sessionID
                    }

                case "function_call_output":
                    guard let callID = dictString(payload, key: "call_id"), !callID.isEmpty else { continue }
                    signals.outstandingBlockingNativeToolNameByCallID.removeValue(forKey: callID)
                    guard let output = dictString(payload, key: "output"), !output.isEmpty else { continue }
                    guard let normalizedName = toolNameByCallID[callID] else { continue }

                    if normalizedName == "bash" {
                        if commandExecutionResultIndicatesRunning(raw: output) {
                            signals.runningCallIDs.insert(callID)
                            signals.terminalCallIDs.remove(callID)
                            if let processID = commandExecutionProcessID(from: output) {
                                processIDByCallID[callID] = processID
                                for key in canonicalCommandProcessIDs(for: processID) {
                                    signals.runningProcessIDs.insert(key)
                                    signals.terminalProcessIDs.remove(key)
                                }
                            }
                            if let outputText = commandExecutionOutputText(from: output),
                               !outputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            {
                                appendPersistedCommandOutput(
                                    outputText,
                                    callID: callID,
                                    processID: processIDByCallID[callID],
                                    signals: &signals
                                )
                            }
                        } else if let parsed = parseExecCommandRunningOutput(raw: output) {
                            processIDByCallID[callID] = parsed.processID
                            signals.runningCallIDs.insert(callID)
                            signals.terminalCallIDs.remove(callID)
                            for key in canonicalCommandProcessIDs(for: parsed.processID) {
                                signals.runningProcessIDs.insert(key)
                                signals.terminalProcessIDs.remove(key)
                            }
                            if let normalizedOutput = parsed.output {
                                appendPersistedCommandOutput(
                                    normalizedOutput,
                                    callID: callID,
                                    processID: parsed.processID,
                                    signals: &signals
                                )
                            }
                        } else if commandExecutionResultIndicatesTerminal(raw: output) {
                            signals.runningCallIDs.remove(callID)
                            signals.terminalCallIDs.insert(callID)
                            let processID = commandExecutionProcessID(from: output) ?? processIDByCallID[callID]
                            if let processID {
                                processIDByCallID[callID] = processID
                                for key in canonicalCommandProcessIDs(for: processID) {
                                    signals.runningProcessIDs.remove(key)
                                    signals.terminalProcessIDs.insert(key)
                                }
                            }
                            if let outputText = commandExecutionOutputText(from: output),
                               !outputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            {
                                appendPersistedCommandOutput(
                                    outputText,
                                    callID: callID,
                                    processID: processID,
                                    signals: &signals
                                )
                            }
                        }
                        continue
                    }

                    if normalizedName == "write_stdin",
                       let expectedSessionID = writeStdinSessionIDByCallID[callID],
                       writeStdinResultIndicatesRunning(resultJSON: output, isError: nil)
                    {
                        for key in canonicalCommandProcessIDs(for: expectedSessionID) {
                            signals.runningProcessIDs.insert(key)
                        }
                    }

                default:
                    break
                }
                continue
            }

            guard let method = dictString(root, key: "method"), !method.isEmpty else { continue }
            let payload = root["payload"] as? [String: Any] ?? [:]
            let message = (payload["msg"] as? [String: Any]) ?? payload

            switch method {
            case "codex/event/exec_command_begin":
                guard let callID = dictString(message, key: "call_id"), !callID.isEmpty else { continue }
                toolNameByCallID[callID] = "bash"
                signals.runningCallIDs.insert(callID)
                signals.terminalCallIDs.remove(callID)
                if let processID = dictString(message, key: "process_id"), !processID.isEmpty {
                    processIDByCallID[callID] = processID
                    for key in canonicalCommandProcessIDs(for: processID) {
                        signals.runningProcessIDs.insert(key)
                        signals.terminalProcessIDs.remove(key)
                    }
                }

            case "codex/event/exec_command_output_delta",
                 "item/commandExecution/outputDelta":
                let callID =
                    dictString(message, key: "call_id")
                        ?? dictString(message, key: "itemId")
                        ?? dictString(message, key: "item_id")
                        ?? dictString(payload, key: "itemId")
                        ?? dictString(payload, key: "item_id")
                let processID =
                    dictString(message, key: "process_id")
                        ?? dictString(message, key: "processId")
                        ?? (callID.flatMap { processIDByCallID[$0] })
                if let callID, !callID.isEmpty {
                    signals.runningCallIDs.insert(callID)
                    signals.terminalCallIDs.remove(callID)
                    toolNameByCallID[callID] = toolNameByCallID[callID] ?? "bash"
                }
                if let processID, !processID.isEmpty {
                    if let callID, !callID.isEmpty {
                        processIDByCallID[callID] = processID
                    }
                    for key in canonicalCommandProcessIDs(for: processID) {
                        signals.runningProcessIDs.insert(key)
                        signals.terminalProcessIDs.remove(key)
                    }
                }
                let decodedChunk =
                    decodePersistedExecOutputChunk(dictString(message, key: "chunk"))
                        ?? dictString(message, key: "delta")
                        ?? dictString(message, key: "output")
                        ?? dictString(payload, key: "delta")
                if let decodedChunk,
                   !decodedChunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    appendPersistedCommandOutput(
                        decodedChunk,
                        callID: callID,
                        processID: processID,
                        signals: &signals
                    )
                }

            case "codex/event/exec_command_end":
                guard let callID = dictString(message, key: "call_id"), !callID.isEmpty else { continue }
                signals.runningCallIDs.remove(callID)
                signals.terminalCallIDs.insert(callID)
                let processID =
                    dictString(message, key: "process_id")
                        ?? dictString(message, key: "processId")
                        ?? processIDByCallID[callID]
                if let processID, !processID.isEmpty {
                    processIDByCallID[callID] = processID
                    for key in canonicalCommandProcessIDs(for: processID) {
                        signals.runningProcessIDs.remove(key)
                        signals.terminalProcessIDs.insert(key)
                    }
                }
                let endOutput =
                    dictString(message, key: "aggregated_output")
                        ?? dictString(message, key: "formatted_output")
                        ?? dictString(message, key: "stdout")
                        ?? dictString(message, key: "output")
                if let endOutput,
                   !endOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    appendPersistedCommandOutput(
                        endOutput,
                        callID: callID,
                        processID: processID,
                        signals: &signals
                    )
                }

            case "item/started", "item/completed":
                guard let item = payload["item"] as? [String: Any] else { continue }
                let typeRaw = dictString(item, key: "type")?.lowercased() ?? ""
                guard typeRaw.contains("commandexecution") else { continue }

                let callID = dictString(item, key: "id")
                let statusWord = dictString(item, key: "status")?.lowercased()
                let processID =
                    dictString(item, key: "processId")
                        ?? dictString(item, key: "process_id")
                        ?? (callID.flatMap { processIDByCallID[$0] })
                if let callID, !callID.isEmpty {
                    toolNameByCallID[callID] = "bash"
                    let hasTerminalLifecycle = method == "item/completed"
                        || (statusWord.map { commandExecutionTerminalStatusWords.contains($0) } ?? false)
                    if hasTerminalLifecycle {
                        signals.runningCallIDs.remove(callID)
                        signals.terminalCallIDs.insert(callID)
                    } else if statusWord.map({
                        commandExecutionRunningStatusWords.contains($0) || $0 == "inprogress"
                    }) == true {
                        signals.runningCallIDs.insert(callID)
                        signals.terminalCallIDs.remove(callID)
                    }
                }
                if let processID, !processID.isEmpty {
                    if let callID, !callID.isEmpty {
                        processIDByCallID[callID] = processID
                    }
                    let hasTerminalLifecycle = method == "item/completed"
                        || (statusWord.map { commandExecutionTerminalStatusWords.contains($0) } ?? false)
                    if hasTerminalLifecycle {
                        for key in canonicalCommandProcessIDs(for: processID) {
                            signals.runningProcessIDs.remove(key)
                            signals.terminalProcessIDs.insert(key)
                        }
                    } else if statusWord.map({
                        commandExecutionRunningStatusWords.contains($0) || $0 == "inprogress"
                    }) == true {
                        for key in canonicalCommandProcessIDs(for: processID) {
                            signals.runningProcessIDs.insert(key)
                            signals.terminalProcessIDs.remove(key)
                        }
                    }
                }
                if let output =
                    dictString(item, key: "aggregatedOutput")
                        ?? dictString(item, key: "aggregated_output"),
                        !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    appendPersistedCommandOutput(
                        output,
                        callID: callID,
                        processID: processID,
                        signals: &signals
                    )
                }

            case "codex/event/mcp_tool_call_begin":
                guard let callID = dictString(message, key: "call_id"), !callID.isEmpty else { continue }
                let invocation = message["invocation"] as? [String: Any] ?? [:]
                let normalizedName = normalizedExternalToolName(dictString(invocation, key: "tool"))
                if let normalizedName {
                    toolNameByCallID[callID] = normalizedName
                }
                if normalizedName == "write_stdin" {
                    if let arguments = invocation["arguments"] as? [String: Any],
                       let argsJSON = CommandExecutionPayloadHelper.encodeJSONObject(arguments),
                       let sessionID = writeStdinSessionID(from: argsJSON)
                    {
                        writeStdinSessionIDByCallID[callID] = sessionID
                    } else if let arguments = dictString(invocation, key: "arguments"),
                              let sessionID = writeStdinSessionID(from: arguments)
                    {
                        writeStdinSessionIDByCallID[callID] = sessionID
                    }
                }

            case "codex/event/mcp_tool_call_end":
                guard let callID = dictString(message, key: "call_id"), !callID.isEmpty else { continue }
                let invocation = message["invocation"] as? [String: Any] ?? [:]
                let normalizedName =
                    normalizedExternalToolName(dictString(invocation, key: "tool"))
                        ?? toolNameByCallID[callID]
                guard let normalizedName else { continue }
                toolNameByCallID[callID] = normalizedName
                let outputText = textFromMCPToolResult(message["result"])

                if normalizedName == "bash", let outputText, !outputText.isEmpty {
                    if commandExecutionResultIndicatesRunning(raw: outputText) {
                        signals.runningCallIDs.insert(callID)
                        signals.terminalCallIDs.remove(callID)
                        if let processID = commandExecutionProcessID(from: outputText) {
                            processIDByCallID[callID] = processID
                            for key in canonicalCommandProcessIDs(for: processID) {
                                signals.runningProcessIDs.insert(key)
                                signals.terminalProcessIDs.remove(key)
                            }
                        }
                        if let formattedOutput = commandExecutionOutputText(from: outputText),
                           !formattedOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        {
                            appendPersistedCommandOutput(
                                formattedOutput,
                                callID: callID,
                                processID: processIDByCallID[callID],
                                signals: &signals
                            )
                        }
                    } else if let parsed = parseExecCommandRunningOutput(raw: outputText) {
                        processIDByCallID[callID] = parsed.processID
                        signals.runningCallIDs.insert(callID)
                        signals.terminalCallIDs.remove(callID)
                        for key in canonicalCommandProcessIDs(for: parsed.processID) {
                            signals.runningProcessIDs.insert(key)
                            signals.terminalProcessIDs.remove(key)
                        }
                        if let parsedOutput = parsed.output {
                            appendPersistedCommandOutput(
                                parsedOutput,
                                callID: callID,
                                processID: parsed.processID,
                                signals: &signals
                            )
                        }
                    } else if commandExecutionResultIndicatesTerminal(raw: outputText) {
                        signals.runningCallIDs.remove(callID)
                        signals.terminalCallIDs.insert(callID)
                        let processID = commandExecutionProcessID(from: outputText) ?? processIDByCallID[callID]
                        if let processID {
                            processIDByCallID[callID] = processID
                            for key in canonicalCommandProcessIDs(for: processID) {
                                signals.runningProcessIDs.remove(key)
                                signals.terminalProcessIDs.insert(key)
                            }
                        }
                        if let formattedOutput = commandExecutionOutputText(from: outputText),
                           !formattedOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        {
                            appendPersistedCommandOutput(
                                formattedOutput,
                                callID: callID,
                                processID: processID,
                                signals: &signals
                            )
                        }
                    }
                    continue
                }

                if normalizedName == "write_stdin",
                   let expectedSessionID = writeStdinSessionIDByCallID[callID],
                   let outputText,
                   writeStdinResultIndicatesRunning(resultJSON: outputText, isError: nil)
                {
                    for key in canonicalCommandProcessIDs(for: expectedSessionID) {
                        signals.runningProcessIDs.insert(key)
                    }
                    if let parsed = parseExecCommandRunningOutput(raw: outputText),
                       let parsedOutput = parsed.output
                    {
                        appendPersistedCommandOutput(
                            parsedOutput,
                            callID: callID,
                            processID: expectedSessionID,
                            signals: &signals
                        )
                    }
                }

            default:
                continue
            }
        }
        return signals
    }

    package static func persistedOutstandingBlockingNativeToolCallNames(
        fromRolloutPath path: String
    ) -> [String] {
        let signals = loadPersistedCommandSignals(fromRolloutPath: path)
        return Array(Set(signals.outstandingBlockingNativeToolNameByCallID.values)).sorted()
    }

    package static func appendPersistedCommandOutput(
        _ rawOutput: String,
        callID: String?,
        processID: String?,
        signals: inout PersistedCommandSignals
    ) {
        let sanitized = sanitizeCommandOutput(rawOutput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else { return }
        if let callID, !callID.isEmpty {
            signals.outputByCallID[callID] = mergePersistedCommandOutput(
                existing: signals.outputByCallID[callID],
                appended: sanitized
            )
        }
        for key in canonicalCommandProcessIDs(for: processID) {
            signals.outputByProcessID[key] = mergePersistedCommandOutput(
                existing: signals.outputByProcessID[key],
                appended: sanitized
            )
        }
    }

    package static func mergePersistedCommandOutput(existing: String?, appended: String) -> String {
        let existingTrimmed = existing?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existingTrimmed.isEmpty {
            return cappedRunningOutput(appended)
        }
        if existingTrimmed.hasSuffix(appended) {
            return cappedRunningOutput(existingTrimmed)
        }
        let needsSeparator = !existingTrimmed.hasSuffix("\n") && !appended.hasPrefix("\n")
        let merged = existingTrimmed + (needsSeparator ? "\n" : "") + appended
        return cappedRunningOutput(merged)
    }

    package static func decodePersistedExecOutputChunk(_ chunk: String?) -> String? {
        guard let chunk, !chunk.isEmpty else { return nil }
        guard let data = Data(base64Encoded: chunk),
              let decoded = String(data: data, encoding: .utf8),
              !decoded.isEmpty
        else {
            return chunk
        }
        return decoded
    }

    package static func mcpToolResultIsError(_ value: Any?) -> Bool? {
        guard let result = value as? [String: Any] else { return nil }
        if result["Err"] != nil {
            return true
        }
        if let ok = result["Ok"] as? [String: Any], let isError = ok["isError"] as? Bool {
            return isError
        }
        return nil
    }

    package static func textFromMCPToolResult(_ value: Any?) -> String? {
        guard let result = value as? [String: Any],
              let ok = result["Ok"] as? [String: Any]
        else {
            return nil
        }
        if let content = ok["content"] as? [[String: Any]] {
            let text = content
                .compactMap { block -> String? in
                    guard (block["type"] as? String) == "text" else { return nil }
                    return block["text"] as? String
                }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        if let text = ok["text"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    package static func parseExecCommandRunningOutput(raw: String) -> (processID: String, output: String?)? {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard let processRange = normalized.range(of: #"Process running with session ID\s+([0-9]+)"#, options: .regularExpression) else {
            return nil
        }
        let processLine = String(normalized[processRange])
        let processID = processLine.components(separatedBy: CharacterSet.decimalDigits.inverted).joined()
        guard !processID.isEmpty else { return nil }

        var outputText: String?
        if let outputHeaderRange = normalized.range(of: "Output:\n") {
            let tail = String(normalized[outputHeaderRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                let sanitizedTail = sanitizeCommandOutput(tail)
                if !sanitizedTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    outputText = sanitizedTail
                }
            }
        }
        return (processID, outputText)
    }

    package static func commandExecutionOutputText(from raw: String?) -> String? {
        guard let object = jsonObject(from: raw) else { return nil }
        return CommandExecutionPayloadHelper.outputText(from: object)
    }

    package static func mergeCommandExecutionCompletionPayload(
        existing: String?,
        incoming: String,
        argsJSON: String?
    ) -> String {
        guard var incomingObject = jsonObject(from: incoming) else { return incoming }
        guard commandExecutionObjectIsCommandLike(incomingObject) else { return incoming }

        let incomingCommand = dictString(incomingObject, key: "command")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let incomingProcessID = commandExecutionProcessID(from: incoming)
        let incomingOutput = CommandExecutionPayloadHelper.outputText(from: incomingObject)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if (incomingCommand?.isEmpty != false) || incomingProcessID == nil || (incomingOutput?.isEmpty != false) {
            let existingObject = jsonObject(from: existing)

            if incomingCommand?.isEmpty != false,
               let existingCommand = dictString(existingObject ?? [:], key: "command")?
               .trimmingCharacters(in: .whitespacesAndNewlines),
               !existingCommand.isEmpty
            {
                incomingObject["command"] = existingCommand
            } else if incomingCommand?.isEmpty != false,
                      let argsObject = jsonObject(from: argsJSON),
                      let argsCommand = commandFromCommandPayload(argsObject),
                      !argsCommand.isEmpty
            {
                incomingObject["command"] = argsCommand
            }

            if incomingProcessID == nil,
               let existingProcessID = commandExecutionProcessID(from: existing),
               !existingProcessID.isEmpty
            {
                incomingObject["processId"] = existingProcessID
                incomingObject.removeValue(forKey: "process_id")
            }

            if incomingOutput?.isEmpty != false,
               let existingOutput = CommandExecutionPayloadHelper.outputText(from: existingObject ?? [:])?
               .trimmingCharacters(in: .whitespacesAndNewlines),
               !existingOutput.isEmpty
            {
                incomingObject["aggregatedOutput"] = cappedRunningOutput(sanitizeCommandOutput(existingOutput))
                incomingObject.removeValue(forKey: "aggregated_output")
            }
        }

        return CommandExecutionPayloadHelper.encodeJSONObject(incomingObject) ?? incoming
    }

    package static func commandFromCommandPayload(_ value: Any?) -> String? {
        if let object = value as? [String: Any] {
            for key in ["command", "cmd", "input", "text", "value", "argv", "args"] {
                if let command = commandFromCommandPayload(object[key]), !command.isEmpty {
                    return command
                }
            }
            if let invocationCommand = commandFromCommandPayload(object["invocation"]), !invocationCommand.isEmpty {
                return invocationCommand
            }
            if let argumentsCommand = commandFromCommandPayload(object["arguments"]), !argumentsCommand.isEmpty {
                return argumentsCommand
            }
            return nil
        }

        if let array = value as? [Any] {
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
            if !parts.isEmpty {
                return parts.joined(separator: " ")
            }
            for nested in array {
                if let command = commandFromCommandPayload(nested), !command.isEmpty {
                    return command
                }
            }
            return nil
        }

        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return nil }
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") || trimmed.hasPrefix("\""),
               let data = trimmed.data(using: .utf8),
               let nested = try? JSONSerialization.jsonObject(with: data, options: []),
               let nestedCommand = commandFromCommandPayload(nested),
               !nestedCommand.isEmpty
            {
                return nestedCommand
            }
            if trimmed.count >= 2,
               let first = trimmed.first,
               let last = trimmed.last,
               first == last,
               first == "\"" || first == "'"
            {
                let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty { return inner }
            }
            return trimmed
        }

        if let number = value as? NSNumber {
            let trimmed = number.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    package static func sanitizedCommandExecutionResultJSON(_ raw: String) -> String {
        guard var object = jsonObject(from: raw) else {
            return sanitizeCommandOutput(raw)
        }
        guard CommandExecutionPayloadHelper.sanitizeOutputFields(in: &object),
              let json = CommandExecutionPayloadHelper.encodeJSONObject(object)
        else {
            return raw
        }
        return json
    }

    package static func sanitizeCommandOutput(_ raw: String) -> String {
        CommandExecutionOutputSanitizer.sanitize(raw)
    }

    package static let commandExecutionOutputKeys: [String] = [
        "formattedOutput",
        "formatted_output",
        "aggregatedOutput",
        "aggregated_output",
        "output",
        "stdout",
        "stderr",
        "combinedOutput",
        "combined_output",
        "recentOutput",
        "recent_output",
        "text",
        "message",
        "content",
        "result",
        "log",
        "logs"
    ]

    package static let commandExecutionRunningStatusWords: Set<String> = [
        "running", "in_progress", "inprogress", "in-progress", "pending"
    ]
    package static let commandExecutionTerminalStatusWords: Set<String> = [
        "completed", "complete", "success", "succeeded", "ok", "failed", "failure", "error",
        "cancelled", "canceled", "terminated", "stopped", "done", "exited", "finished",
        "timeout", "timed_out", "killed"
    ]

    package static func commandExecutionResultIndicatesRunning(raw: String?) -> Bool {
        guard let object = jsonObject(from: raw) else { return false }
        guard commandExecutionObjectIsCommandLike(object) else { return false }

        let exitCode = commandExecutionExitCode(from: object)
        let processID = commandExecutionProcessID(from: raw)

        if let statusWord = commandExecutionStatusWord(from: object),
           commandExecutionRunningStatusWords.contains(statusWord)
        {
            return true
        }

        if let exitCode {
            if exitCode >= 0 {
                return false
            }
            if processID != nil {
                return true
            }
        }

        return false
    }

    package static func shouldPatchCommandExecutionRunningPayload(
        raw: String?,
        processID: String?,
        appendOutput: String?
    ) -> Bool {
        if appendOutput?.isEmpty == false {
            return true
        }
        guard let object = jsonObject(from: raw) else {
            return true
        }
        guard commandExecutionObjectIsCommandLike(object) else {
            return true
        }
        if object["process_id"] != nil
            || object["aggregated_output"] != nil
            || object["exit_code"] != nil
            || object["code"] != nil
        {
            return true
        }
        if commandExecutionExitCode(from: object) != nil {
            return true
        }
        let existingProcessID =
            dictString(object, key: "processId")
                ?? dictString(object, key: "process_id")
        if let processID = processID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !processID.isEmpty,
           processID != existingProcessID
        {
            return true
        }
        guard let statusWord = commandExecutionStatusWord(from: object) else {
            return true
        }
        return !commandExecutionRunningStatusWords.contains(statusWord)
    }

    package static func commandExecutionResultIndicatesTerminal(raw: String?) -> Bool {
        guard let object = jsonObject(from: raw) else { return false }
        let exitCode = commandExecutionExitCode(from: object)
        let processID = commandExecutionProcessID(from: raw)

        if let exitCode {
            if exitCode >= 0 {
                return true
            }
            // Some wrappers report status=failed + exitCode<0 while the underlying
            // process is still running. Keep those non-terminal when we have a PID.
            return processID == nil
        }

        if let statusWord = commandExecutionStatusWord(from: object) {
            if commandExecutionRunningStatusWords.contains(statusWord) {
                return false
            }
            if commandExecutionTerminalStatusWords.contains(statusWord) {
                return true
            }
        }
        if dictBool(object, key: "success") == true || dictBool(object, key: "ok") == true {
            return true
        }
        if let errorText = dictString(object, key: "error")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !errorText.isEmpty
        {
            return true
        }
        return false
    }

    package static func commandExecutionObjectIsCommandLike(_ object: [String: Any]) -> Bool {
        let type = dictString(object, key: "type")?.lowercased() ?? ""
        return type.contains("command")
    }

    package static func commandExecutionExitCode(from object: [String: Any]) -> Int? {
        dictInt(object, key: "exitCode")
            ?? dictInt(object, key: "exit_code")
            ?? dictInt(object, key: "code")
    }

    package static func commandExecutionStatusWord(from object: [String: Any]) -> String? {
        dictString(object, key: "status")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    package static func jsonObject(from raw: String?) -> [String: Any]? {
        JSONDictionaryHelpers.object(from: raw)
    }

    package static func dictString(_ object: [String: Any], key: String) -> String? {
        JSONDictionaryHelpers.string(object, key: key)
    }

    package static func dictBool(_ object: [String: Any], key: String) -> Bool? {
        JSONDictionaryHelpers.bool(object, key: key)
    }

    package static func dictInt(_ object: [String: Any], key: String) -> Int? {
        JSONDictionaryHelpers.int(object, key: key)
    }

    package static func stableInvocationID(from rawItemID: String?) -> UUID? {
        guard let raw = rawItemID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let parsed = UUID(uuidString: raw) {
            return parsed
        }

        // Codex sometimes emits non-UUID tool item IDs (for example "call_...").
        // Build a deterministic UUID so started/completed lifecycle events can still pair.
        var hashA: UInt64 = 0xCBF2_9CE4_8422_2325
        var hashB: UInt64 = 0x9E37_79B9_7F4A_7C15
        for (index, byte) in raw.utf8.enumerated() {
            hashA ^= UInt64(byte)
            hashA &*= 0x100_0000_01B3
            hashB ^= UInt64(byte) &+ UInt64(index & 0xFF)
            hashB &*= 0x100_0000_01B3
            hashB = (hashB << 13) | (hashB >> 51)
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        bytes.append(contentsOf: withUnsafeBytes(of: hashA.bigEndian) { Array($0) })
        bytes.append(contentsOf: withUnsafeBytes(of: hashB.bigEndian) { Array($0) })
        guard bytes.count == 16 else { return nil }

        // RFC 4122 variant + version 5-like marker for synthetic deterministic UUIDs.
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80

        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    package static func toolItemCandidates(fromParams params: [String: Any]) -> [[String: Any]] {
        var candidates: [[String: Any]] = []
        if let item = params["item"] as? [String: Any] {
            candidates.append(item)
        }
        if let msg = params["msg"] as? [String: Any] {
            if let item = msg["item"] as? [String: Any] {
                candidates.append(item)
            }
            candidates.append(msg)
        }
        if let payload = params["payload"] as? [String: Any] {
            if let item = payload["item"] as? [String: Any] {
                candidates.append(item)
            }
            candidates.append(payload)
        }
        if let event = params["event"] as? [String: Any] {
            if let item = event["item"] as? [String: Any] {
                candidates.append(item)
            }
            candidates.append(event)
        }
        candidates.append(params)
        return candidates
    }

    package static func normalizedExternalToolName(_ raw: String?) -> String? {
        guard let acceptedName = AgentToolNamePolicy.accepted(raw) else { return nil }
        let trimmed = acceptedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()
        let suffix = lowered.split(separator: ".").last.map(String.init) ?? lowered
        if suffix == "local_shell" || suffix == "shell" || suffix == "unified_exec" || suffix == "exec_command" || suffix == "run_shell_command" {
            return "bash"
        }
        if suffix == "filechange" || suffix == "file_change" {
            return "apply_patch"
        }
        return suffix
    }

    package static func writeStdinSessionID(from argsJSON: String?) -> String? {
        guard let object = jsonObject(from: argsJSON) else { return nil }
        for key in ["session_id", "sessionId", "sessionID"] {
            if let string = dictString(object, key: key), !string.isEmpty {
                return string
            }
            if let number = object[key] as? NSNumber {
                return number.stringValue
            }
        }
        return nil
    }

    package static func writeStdinIsPoll(argsJSON: String?) -> Bool {
        guard let object = jsonObject(from: argsJSON) else { return false }
        if let chars = dictString(object, key: "chars") {
            return chars.isEmpty
        }
        return false
    }

    package static func writeStdinResultIndicatesRunning(
        resultJSON: String?,
        isError: Bool?
    ) -> Bool {
        guard isError != true else { return false }
        guard let object = writeStdinResultObject(from: resultJSON) else { return false }
        if commandExecutionExitCode(from: object) != nil {
            return false
        }
        if let error = dictString(object, key: "error")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !error.isEmpty
        {
            return false
        }
        if let status = dictString(object, key: "status")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        {
            if commandExecutionRunningStatusWords.contains(status) {
                return true
            }
            if commandExecutionTerminalStatusWords.contains(status) {
                return false
            }
        }
        return false
    }

    package static func writeStdinResultObject(from raw: String?) -> [String: Any]? {
        guard let object = jsonObject(from: raw) else { return nil }
        if object["Ok"] != nil || object["Err"] != nil {
            if let extracted = textFromMCPToolResult(object),
               let extractedObject = jsonObject(from: extracted)
            {
                return extractedObject
            }
        }
        return object
    }

    package static func commandExecutionProcessID(from raw: String?) -> String? {
        guard let object = jsonObject(from: raw) else { return nil }
        for key in ["processId", "process_id"] {
            if let value = dictString(object, key: key), !value.isEmpty {
                return value
            }
            if let number = object[key] as? NSNumber {
                return number.stringValue
            }
        }
        return nil
    }

    package static func canonicalCommandProcessIDs(for rawProcessID: String?) -> [String] {
        guard let rawProcessID = rawProcessID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawProcessID.isEmpty
        else {
            return []
        }
        let lowercased = rawProcessID.lowercased()
        if lowercased.hasPrefix("session:") {
            let bare = String(rawProcessID.dropFirst("session:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if bare.isEmpty {
                return [rawProcessID]
            }
            if bare == rawProcessID {
                return [rawProcessID]
            }
            return [rawProcessID, bare]
        }
        return [rawProcessID, "session:\(rawProcessID)"]
    }

    package static func commandExecutionCallID(from raw: String?) -> String? {
        guard let object = jsonObject(from: raw) else { return nil }
        for key in ["id", "callId", "call_id"] {
            if let value = dictString(object, key: key), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    package enum CommandExecutionPayloadHelper {
        package static func object(from raw: String?) -> [String: Any] {
            CodexRolloutSignals.jsonObject(from: raw) ?? [:]
        }

        package static func seedAggregatedOutputIfNeeded(object: inout [String: Any], raw: String?) {
            guard object.isEmpty,
                  let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return }
            let sanitizedRaw = CodexRolloutSignals.sanitizeCommandOutput(raw)
            guard !sanitizedRaw.isEmpty else { return }
            object["aggregatedOutput"] = sanitizedRaw
        }

        package static func markRunning(object: inout [String: Any], processID: String?) {
            object["type"] = (CodexRolloutSignals.dictString(object, key: "type")?.isEmpty == false)
                ? object["type"]
                : "commandExecution"
            object["status"] = "running"
            object.removeValue(forKey: "exitCode")
            object.removeValue(forKey: "exit_code")
            object.removeValue(forKey: "code")

            let existingProcessID =
                CodexRolloutSignals.dictString(object, key: "processId")
                    ?? CodexRolloutSignals.dictString(object, key: "process_id")
            if let processID, !processID.isEmpty {
                object["processId"] = processID
            } else if let existingProcessID, !existingProcessID.isEmpty {
                object["processId"] = existingProcessID
            }
            object.removeValue(forKey: "process_id")
        }

        package static func mergeAggregatedOutput(object: inout [String: Any], appendOutput: String?) {
            var aggregatedOutput =
                CodexRolloutSignals.dictString(object, key: "aggregatedOutput")
                    ?? CodexRolloutSignals.dictString(object, key: "aggregated_output")
                    ?? outputText(from: object)
                    ?? ""
            // Avoid re-sanitizing the full accumulated transcript on every delta append.
            // Sanitize existing output only when it still contains control/escape markers.
            if !aggregatedOutput.isEmpty, containsControlOrEscapeMarkers(aggregatedOutput) {
                aggregatedOutput = CodexRolloutSignals.sanitizeCommandOutput(aggregatedOutput)
            }
            if let appendOutput, !appendOutput.isEmpty {
                let sanitizedAppend = CodexRolloutSignals.sanitizeCommandOutput(appendOutput)
                if !sanitizedAppend.isEmpty {
                    aggregatedOutput += sanitizedAppend
                }
            }
            if !aggregatedOutput.isEmpty {
                object["aggregatedOutput"] = CodexRolloutSignals.cappedRunningOutput(aggregatedOutput)
            }
            object.removeValue(forKey: "aggregated_output")
        }

        package static func outputText(from object: [String: Any]) -> String? {
            for key in CodexRolloutSignals.commandExecutionOutputKeys {
                if let value = CodexRolloutSignals.dictString(object, key: key) {
                    let sanitized = CodexRolloutSignals.sanitizeCommandOutput(value)
                    let trimmed = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return sanitized
                    }
                }
            }
            return nil
        }

        package static func sanitizeOutputFields(in object: inout [String: Any]) -> Bool {
            var didChange = false
            for key in CodexRolloutSignals.commandExecutionOutputKeys {
                guard let value = CodexRolloutSignals.dictString(object, key: key) else { continue }
                let sanitized = CodexRolloutSignals.sanitizeCommandOutput(value)
                guard sanitized != value else { continue }
                object[key] = sanitized
                didChange = true
            }
            return didChange
        }

        package static func encodeJSONObject(_ object: [String: Any]) -> String? {
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object, options: []),
                  let json = String(data: data, encoding: .utf8)
            else {
                return nil
            }
            return json
        }

        private static func containsControlOrEscapeMarkers(_ text: String) -> Bool {
            text.contains("\u{001B}")
                || text.contains("\u{009B}")
                || text.contains("\u{0008}")
                || text.contains("\r")
        }
    }

    package static func withCommandExecutionRunningStatus(
        raw: String?,
        processID: String?,
        appendOutput: String?
    ) -> String {
        var object = CommandExecutionPayloadHelper.object(from: raw)
        CommandExecutionPayloadHelper.seedAggregatedOutputIfNeeded(object: &object, raw: raw)
        CommandExecutionPayloadHelper.markRunning(object: &object, processID: processID)
        CommandExecutionPayloadHelper.mergeAggregatedOutput(object: &object, appendOutput: appendOutput)
        return CommandExecutionPayloadHelper.encodeJSONObject(object)
            ?? (raw ?? "{\"type\":\"commandExecution\",\"status\":\"running\"}")
    }

    package static func cappedRunningOutput(_ raw: String) -> String {
        guard raw.count > maxRunningAggregatedOutputCharacters else { return raw }
        let suffix = String(raw.suffix(maxRunningAggregatedOutputCharacters))
        if suffix.hasPrefix(runningOutputTruncationMarker) {
            return suffix
        }
        return runningOutputTruncationMarker + suffix
    }
}
