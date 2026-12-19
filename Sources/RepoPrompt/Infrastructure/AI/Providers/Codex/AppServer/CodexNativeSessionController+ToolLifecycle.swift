import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext

extension CodexNativeSessionController {
    func emit(_ event: Event) async {
        Self.logCodexDebug("[CodexNativeController] emit \(Self.debugEventSummary(event))")
        #if DEBUG
            writeRawEventLogRecord(
                kind: "event.emit",
                payload: ["summary": Self.debugEventSummary(event)]
            )
        #endif
        currentEventsContinuation()?.yield(event)
    }

    static func debugPreview(_ value: String?, maxLength: Int = 180) -> String {
        guard let value else { return "nil" }
        let normalized = value.replacingOccurrences(of: "\n", with: "\\n")
        if normalized.count <= maxLength {
            return normalized
        }
        let prefix = normalized.prefix(maxLength)
        return "\(prefix)…[\(normalized.count) chars]"
    }

    static func debugEventSummary(_ event: Event) -> String {
        switch event {
        case let .assistantDelta(delta):
            "assistantDelta chars=\(delta.count)"
        case let .canonicalAssistantDelta(text, scope):
            "canonicalAssistantDelta chars=\(text.count) turnID=\(scope.turnID) itemID=\(scope.itemID)"
        case let .assistantCompleted(payload):
            "assistantCompleted chars=\(payload.text.count) turnID=\(payload.scope.turnID) itemID=\(payload.scope.itemID)"
        case let .reasoningDelta(payload):
            "reasoningDelta kind=\(payload.kind) chars=\(payload.text.count) itemID=\(payload.itemID ?? "nil") groupID=\(payload.groupID ?? "nil")"
        case let .reasoningCompleted(payload):
            "reasoningCompleted summary=\(payload.summary.count) content=\(payload.content.count) turnID=\(payload.scope.turnID) itemID=\(payload.scope.itemID)"
        case let .toolCall(name, invocationID, _, _):
            "toolCall tool=\(name) invocationID=\(invocationID?.uuidString ?? "nil")"
        case let .toolResult(name, invocationID, _, resultJSON, isError, _):
            "toolResult tool=\(name) invocationID=\(invocationID?.uuidString ?? "nil") isError=\(isError.map(String.init(describing:)) ?? "nil") resultChars=\(resultJSON.count)"
        case let .commandExecutionRunning(update):
            "commandExecutionRunning invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)"
        case let .approvalRequest(request):
            "approvalRequest kind=\(request.kind)"
        case .permissionsRequest:
            "permissionsRequest"
        case let .requestUserInput(request):
            "requestUserInput questions=\(request.questions.count)"
        case let .mcpElicitationRequest(request):
            "mcpElicitationRequest server=\(request.serverName ?? "nil")"
        case let .serverRequestIssue(issue):
            "serverRequestIssue kind=\(issue.kind.rawValue) method=\(issue.method)"
        case let .turnStarted(turnID):
            "turnStarted turnID=\(turnID ?? "nil")"
        case let .turnCompleted(turnID, status, failure):
            "turnCompleted turnID=\(turnID ?? "nil") status=\(status) failure=\(failure != nil)"
        case let .contextCompacted(turnID):
            "contextCompacted turnID=\(turnID ?? "nil")"
        case .responseUsage:
            "responseUsage"
        case let .tokenUsage(usage):
            "tokenUsage modelContextWindow=\(usage.modelContextWindow.map(String.init(describing:)) ?? "nil") lastTotalTokens=\(usage.lastTotalTokens.map(String.init(describing:)) ?? "nil") totalTotalTokens=\(usage.totalTotalTokens.map(String.init(describing:)) ?? "nil")"
        case let .livenessActivity(activity):
            "livenessActivity kind=\(activity.kind.rawValue) method=\(activity.method) threadID=\(activity.threadID ?? "nil") turnID=\(activity.turnID ?? "nil") itemID=\(activity.itemID ?? "nil")"
        case let .errorNotification(notification):
            "errorNotification willRetry=\(notification.willRetry.map(String.init(describing:)) ?? "nil") message=\(debugPreview(notification.message))"
        case let .error(message):
            "error \(debugPreview(message))"
        case let .system(message):
            "system \(debugPreview(message))"
        }
    }

    enum ToolLifecycleEvent {
        case call(name: String, invocationID: UUID?, argsJSON: String?, dedupKey: String)
        case result(name: String, invocationID: UUID?, argsJSON: String?, resultJSON: String, isError: Bool?, dedupKey: String)
    }

    func emitToolLifecycleEvent(_ toolEvent: ToolLifecycleEvent, method: String, mcpIdentity: MCPToolIdentity? = nil) async {
        switch toolEvent {
        case let .call(name, invocationID, argsJSON, dedupKey):
            let emitted = markToolEventEmitted(key: "call:\(dedupKey)")
            Self.logCodexDebug("[CodexNativeController] toolCall method=\(method) tool=\(name) invocationID=\(invocationID?.uuidString ?? "nil") emitted=\(emitted) args=\(Self.debugPreview(argsJSON))")
            guard emitted else { return }
            await emit(.toolCall(name: name, invocationID: invocationID, argsJSON: argsJSON, mcpIdentity: mcpIdentity))
        case let .result(name, invocationID, argsJSON, resultJSON, isError, dedupKey):
            let emitted = markToolEventEmitted(key: "result:\(dedupKey)")
            Self.logCodexDebug("[CodexNativeController] toolResult method=\(method) tool=\(name) invocationID=\(invocationID?.uuidString ?? "nil") emitted=\(emitted) isError=\(isError.map(String.init(describing:)) ?? "nil") result=\(Self.debugPreview(resultJSON))")
            guard emitted else { return }
            await emit(.toolResult(
                name: name,
                invocationID: invocationID,
                argsJSON: argsJSON,
                resultJSON: resultJSON,
                isError: isError,
                mcpIdentity: mcpIdentity
            ))
            if CodexRolloutSignals.normalizedExternalToolName(name) != "bash",
               let runningUpdate = CodexRolloutSignals.commandExecutionRunningUpdate(
                   fromToolName: name,
                   argsJSON: argsJSON,
                   resultJSON: resultJSON,
                   isError: isError
               )
            {
                Self.logCodexDebug("[CodexNativeController] derivedRunningUpdate source=toolResult tool=\(name) invocationID=\(invocationID?.uuidString ?? "nil") processID=\(runningUpdate.processID ?? "nil") outputChars=\(runningUpdate.appendedOutput?.count ?? 0)")
                await emit(.commandExecutionRunning(runningUpdate))
            }
        }
    }

    static func canonicalItem(from params: [String: Any]) -> [String: Any]? {
        if let item = params["item"] as? [String: Any] {
            return item
        }
        return firstJSONObject(in: params, keys: ["payload", "event"]).flatMap { envelope in
            envelope["item"] as? [String: Any]
        }
    }

    static func canonicalItemScope(
        from params: [String: Any],
        item: [String: Any]? = nil
    ) -> ItemScope? {
        guard let turnID = notificationTurnID(from: params)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !turnID.isEmpty
        else {
            return nil
        }
        let candidate = item ?? canonicalItem(from: params)
        let itemID = candidate.flatMap {
            firstString(in: $0, keys: ["id", "itemId", "item_id", "itemID"])
        } ?? firstString(in: params, keys: ["itemId", "item_id", "itemID"])
        guard let itemID = itemID?.trimmingCharacters(in: .whitespacesAndNewlines), !itemID.isEmpty else {
            return nil
        }
        return ItemScope(turnID: turnID, itemID: itemID)
    }

    static func stringArray(from value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { stringScalarValue(from: $0) }
    }

    func markCanonicalItemCompleted(_ scope: ItemScope) -> Bool {
        guard completedCanonicalItemScopes.insert(scope).inserted else { return false }
        completedCanonicalItemScopeOrder.append(scope)
        if completedCanonicalItemScopeOrder.count > Self.maxCompletedCanonicalItemScopes {
            let overflow = completedCanonicalItemScopeOrder.count - Self.maxCompletedCanonicalItemScopes
            for expiredScope in completedCanonicalItemScopeOrder.prefix(overflow) {
                completedCanonicalItemScopes.remove(expiredScope)
            }
            completedCanonicalItemScopeOrder.removeFirst(overflow)
        }
        return true
    }

    func markCanonicalAssistantCompletion(turnID: String) {
        guard canonicalAssistantCompletionTurnIDs.insert(turnID).inserted else { return }
        canonicalAssistantCompletionTurnOrder.append(turnID)
        if canonicalAssistantCompletionTurnOrder.count > Self.maxCanonicalCompletionTurnIDs {
            let expiredTurnID = canonicalAssistantCompletionTurnOrder.removeFirst()
            canonicalAssistantCompletionTurnIDs.remove(expiredTurnID)
        }
    }

    func markContextCompactionEmitted(turnID: String?, canonical: Bool) -> Bool {
        let key = turnID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedKey = key.isEmpty ? "__unscoped__" : key
        if canonical {
            let isFirstCanonicalForTurn = canonicalContextCompactionTurnIDs.insert(normalizedKey).inserted
            if isFirstCanonicalForTurn {
                canonicalContextCompactionTurnOrder.append(normalizedKey)
                if canonicalContextCompactionTurnOrder.count > Self.maxCanonicalCompletionTurnIDs {
                    let expiredTurnID = canonicalContextCompactionTurnOrder.removeFirst()
                    canonicalContextCompactionTurnIDs.remove(expiredTurnID)
                }
            }
            return !isFirstCanonicalForTurn || !deprecatedContextCompactionTurnIDs.contains(normalizedKey)
        }
        guard !canonicalContextCompactionTurnIDs.contains(normalizedKey),
              deprecatedContextCompactionTurnIDs.insert(normalizedKey).inserted
        else {
            return false
        }
        deprecatedContextCompactionTurnOrder.append(normalizedKey)
        if deprecatedContextCompactionTurnOrder.count > Self.maxCanonicalCompletionTurnIDs {
            let expiredTurnID = deprecatedContextCompactionTurnOrder.removeFirst()
            deprecatedContextCompactionTurnIDs.remove(expiredTurnID)
        }
        return true
    }

    func parseCanonicalMCPToolLifecycleEvent(
        method: String,
        item: [String: Any]
    ) -> ToolLifecycleEvent? {
        guard method == "item/started" || method == "item/completed" else { return nil }
        guard let itemID = stringValue(from: item, keys: ["id", "itemId", "item_id"]), !itemID.isEmpty else {
            return nil
        }
        var candidate = item
        if let tool = stringValue(from: item, keys: ["tool"]), !tool.isEmpty {
            candidate["name"] = tool
        }
        if let server = stringValue(from: item, keys: ["server"]), !server.isEmpty {
            candidate["serverName"] = server
        }
        guard let toolName = normalizedToolName(from: candidate) else { return nil }
        let invocationID = invocationID(from: itemID)
        let argsJSON = toolArgsJSON(from: candidate, toolName: toolName)
        let dedupKey = toolDedupKey(
            itemID: itemID,
            toolName: toolName,
            argsJSON: argsJSON,
            resultJSON: nil
        )
        if method == "item/started" {
            return .call(
                name: toolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                dedupKey: dedupKey
            )
        }

        let status = stringValue(from: item, keys: ["status"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let errorValue = item["error"].flatMap { $0 is NSNull ? nil : $0 }
        let resultValue = item["result"].flatMap { $0 is NSNull ? nil : $0 }
        let resultJSON: String = if let errorValue {
            jsonString(from: errorValue) ?? #"{"status":"failed"}"#
        } else if let resultValue {
            jsonString(from: resultValue) ?? #"{"status":"completed"}"#
        } else {
            jsonString(from: ["status": status ?? "completed"]) ?? "{}"
        }
        let isError: Bool? = if errorValue != nil || status == "failed" {
            true
        } else if status == "completed" {
            false
        } else {
            nil
        }
        return .result(
            name: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            resultJSON: resultJSON,
            isError: isError,
            dedupKey: dedupKey
        )
    }

    struct ExecCommandBeginEvent {
        let invocationID: UUID?
        let argsJSON: String?
        let processID: String?
        let dedupKey: String
    }

    struct ExecCommandEndEvent {
        let invocationID: UUID?
        let argsJSON: String?
        let resultJSON: String
        let isError: Bool?
        let processID: String?
        let dedupKey: String
    }

    static func isItemLifecycleNotificationMethod(_ method: String) -> Bool {
        method == "item/started" || method == "item/completed"
    }

    static func isItemLifecycleStartedMethod(_ method: String) -> Bool {
        method == "item/started"
    }

    static func isItemLifecycleCompletedMethod(_ method: String) -> Bool {
        method == "item/completed"
    }

    static let minimalCompletedCommandExecutionResultJSON = #"{"type":"commandExecution","status":"completed"}"#

    static func withCommandExecutionCompletedStatus(raw: String?) -> String {
        withCommandExecutionTerminalCompletionStatus(raw: raw, status: "completed")
    }

    static func withCommandExecutionTerminalCompletionStatus(raw: String?, status: String) -> String {
        let normalizedStatus = status
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let fallbackStatus = normalizedStatus.isEmpty ? "completed" : normalizedStatus
        guard var object = JSONDictionaryHelpers.object(from: raw) else {
            return #"{"type":"commandExecution","status":"\#(fallbackStatus)"}"#
        }
        if object.isEmpty {
            return #"{"type":"commandExecution","status":"\#(fallbackStatus)"}"#
        }
        if JSONDictionaryHelpers.string(object, key: "type")?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            object["type"] = "commandExecution"
        }
        object["status"] = fallbackStatus
        if object["processId"] == nil, let legacy = object["process_id"] {
            object["processId"] = legacy
        }
        object.removeValue(forKey: "process_id")

        let resolvedExitCode =
            JSONDictionaryHelpers.int(object, key: "exitCode")
                ?? JSONDictionaryHelpers.int(object, key: "exit_code")
                ?? JSONDictionaryHelpers.int(object, key: "code")
        if let resolvedExitCode, resolvedExitCode >= 0 {
            object["exitCode"] = resolvedExitCode
        } else {
            object.removeValue(forKey: "exitCode")
        }
        object.removeValue(forKey: "exit_code")
        object.removeValue(forKey: "code")

        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let json = String(data: data, encoding: .utf8)
        else {
            return #"{"type":"commandExecution","status":"\#(fallbackStatus)"}"#
        }
        return json
    }

    static func shouldSynthesizeTerminalCommandCompletionPayload(_ raw: String?) -> Bool {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        guard let object = JSONDictionaryHelpers.object(from: raw) else {
            return false
        }
        return object.isEmpty
    }

    func parseToolLifecycleEvent(method: String, params: [String: Any]) -> ToolLifecycleEvent? {
        let lowerMethod = method.lowercased()
        let isStarted = Self.isItemLifecycleStartedMethod(lowerMethod)
        let isCompleted = Self.isItemLifecycleCompletedMethod(lowerMethod)
        guard isStarted || isCompleted else { return nil }

        if let fileChangeEvent = parseFileChangeLifecycleEvent(method: method, params: params) {
            return fileChangeEvent
        }
        if hasNormalizedCommandExecutionCandidate(in: params) {
            return parseNormalizedCommandExecutionLifecycleEvent(method: method, params: params)
        }

        for candidate in toolItemCandidates(from: params) {
            guard isLikelyToolItem(candidate) else { continue }
            guard let toolName = normalizedToolName(from: candidate) else { continue }
            let typeRaw = normalizedTypeString(from: candidate)
            guard !Self.usesRawCanonicalLiveEventFamily(typeRaw: typeRaw) else { continue }
            let itemID = stringValue(from: candidate, keys: [
                "id", "itemId", "item_id", "callId", "call_id", "invocationId", "invocation_id", "toolCallId", "tool_call_id"
            ])
            let invocationID = invocationID(from: itemID)
            let argsJSON = toolArgsJSON(from: candidate, toolName: toolName)

            if isStarted {
                let dedupKey = toolDedupKey(
                    itemID: itemID,
                    toolName: toolName,
                    argsJSON: argsJSON,
                    resultJSON: nil
                )
                return .call(name: toolName, invocationID: invocationID, argsJSON: argsJSON, dedupKey: dedupKey)
            }

            let resultJSON = toolResultJSON(from: candidate, toolName: toolName)
            let isError = toolIsError(from: candidate)
            let isCommandLike = toolName == "bash"
                || typeRaw.contains("command")
                || typeRaw.contains("exec")
                || typeRaw.contains("shell")
            let completedResultJSON: String = {
                if isCommandLike {
                    let commandResultJSON = jsonString(from: candidate) ?? (resultJSON ?? "")
                    if isCompleted,
                       Self.shouldSynthesizeTerminalCommandCompletionPayload(commandResultJSON)
                    {
                        return Self.minimalCompletedCommandExecutionResultJSON
                    }
                    if isCompleted,
                       let object = JSONDictionaryHelpers.object(from: commandResultJSON),
                       let statusWord = CodexRolloutSignals.commandExecutionStatusWord(from: object),
                       CodexRolloutSignals.commandExecutionTerminalStatusWords.contains(statusWord)
                    {
                        return Self.withCommandExecutionTerminalCompletionStatus(
                            raw: commandResultJSON,
                            status: statusWord
                        )
                    }
                    if isCompleted,
                       !CodexRolloutSignals.commandExecutionResultIndicatesTerminal(raw: commandResultJSON)
                    {
                        return Self.withCommandExecutionCompletedStatus(raw: commandResultJSON)
                    }
                    return commandResultJSON
                }
                if let resultJSON, !resultJSON.isEmpty {
                    return resultJSON
                }
                if typeRaw.contains("result") || typeRaw.contains("output") || (isError == true) {
                    return jsonString(from: candidate) ?? ""
                }
                return jsonString(from: candidate) ?? "{}"
            }()
            let normalizedResultJSON = isCommandLike
                ? CodexRolloutSignals.sanitizedCommandExecutionResultJSON(completedResultJSON)
                : completedResultJSON
            let dedupKey = toolDedupKey(
                itemID: itemID,
                toolName: toolName,
                argsJSON: argsJSON,
                resultJSON: normalizedResultJSON
            )
            return .result(
                name: toolName,
                invocationID: invocationID,
                argsJSON: argsJSON,
                resultJSON: normalizedResultJSON,
                isError: isError,
                dedupKey: dedupKey
            )
        }
        return nil
    }

    func hasNormalizedCommandExecutionCandidate(in params: [String: Any]) -> Bool {
        toolItemCandidates(from: params).contains { candidate in
            let typeRaw = normalizedTypeString(from: candidate)
            return typeRaw.contains("commandexecution") || typeRaw.contains("command_execution")
        }
    }

    func parseNormalizedCommandExecutionLifecycleEvent(
        method: String,
        params: [String: Any]
    ) -> ToolLifecycleEvent? {
        let lowerMethod = method.lowercased()
        let isStarted = Self.isItemLifecycleStartedMethod(lowerMethod)
        let isCompleted = Self.isItemLifecycleCompletedMethod(lowerMethod)
        guard isStarted || isCompleted else { return nil }

        for candidate in toolItemCandidates(from: params) {
            let typeRaw = normalizedTypeString(from: candidate)
            guard typeRaw.contains("commandexecution") || typeRaw.contains("command_execution") else {
                continue
            }
            let itemID = stringValue(from: candidate, keys: [
                "id", "itemId", "item_id", "callId", "call_id", "invocationId", "invocation_id"
            ])
            guard shouldAcceptCommandExecutionEvent(itemID: itemID, family: .normalized) else {
                return nil
            }
            let invocationID = invocationID(from: itemID)
            let argsJSON = normalizedCommandExecutionArgsJSON(from: candidate)
            let baseDedupKey = itemID ?? toolDedupKey(
                itemID: nil,
                toolName: "bash",
                argsJSON: argsJSON,
                resultJSON: nil
            )

            if isStarted {
                return .call(
                    name: "bash",
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    dedupKey: baseDedupKey
                )
            }

            let resultJSON = normalizedCommandExecutionResultJSON(from: candidate)
            let object = JSONDictionaryHelpers.object(from: resultJSON) ?? [:]
            let exitCode = CodexRolloutSignals.commandExecutionExitCode(from: object)
            let status = CodexRolloutSignals.commandExecutionStatusWord(from: object)
            let isError = Self.commandExecutionEndIsError(exitCode: exitCode, status: status)
            let dedupKey = itemID ?? toolDedupKey(
                itemID: nil,
                toolName: "bash",
                argsJSON: argsJSON,
                resultJSON: resultJSON
            )
            return .result(
                name: "bash",
                invocationID: invocationID,
                argsJSON: argsJSON,
                resultJSON: resultJSON,
                isError: isError,
                dedupKey: dedupKey
            )
        }
        return nil
    }

    func normalizedCommandExecutionArgsJSON(from candidate: [String: Any]) -> String? {
        var args: [String: Any] = [:]
        if let command = stringValue(from: candidate, keys: ["command", "cmd"]), !command.isEmpty {
            args["command"] = command
        }
        if let cwd = stringValue(from: candidate, keys: ["cwd"]), !cwd.isEmpty {
            args["cwd"] = cwd
        }
        if let processID = stringValue(from: candidate, keys: ["processId", "process_id"]), !processID.isEmpty {
            args["processId"] = processID
        }
        let commandActions = candidate["commandActions"] ?? candidate["command_actions"]
        if let commandActions, JSONSerialization.isValidJSONObject(["commandActions": commandActions]) {
            args["commandActions"] = commandActions
        }
        return args.isEmpty ? nil : jsonString(from: args)
    }

    func normalizedCommandExecutionResultJSON(from candidate: [String: Any]) -> String {
        let rawStatus = stringValue(from: candidate, keys: ["status"])
        let exitCode = intValue(candidate["exitCode"]) ?? intValue(candidate["exit_code"]) ?? intValue(candidate["code"])
        let status: String = {
            if let mapped = Self.normalizedCommandExecutionStatusWord(rawStatus) {
                return mapped
            }
            if let exitCode {
                return exitCode == 0 ? "completed" : "failed"
            }
            return "completed"
        }()

        var payload: [String: Any] = [
            "type": "commandExecution",
            "status": status
        ]
        if let itemID = stringValue(from: candidate, keys: ["id", "itemId", "item_id"]), !itemID.isEmpty {
            payload["id"] = itemID
        }
        if let command = stringValue(from: candidate, keys: ["command", "cmd"]), !command.isEmpty {
            payload["command"] = command
        }
        if let cwd = stringValue(from: candidate, keys: ["cwd"]), !cwd.isEmpty {
            payload["cwd"] = cwd
        }
        if let processID = stringValue(from: candidate, keys: ["processId", "process_id"]), !processID.isEmpty {
            payload["processId"] = processID
        }
        if let source = stringValue(from: candidate, keys: ["source"]), !source.isEmpty {
            payload["source"] = source
        }
        if let exitCode, exitCode >= 0 {
            payload["exitCode"] = exitCode
        }
        if let durationMs = intValue(candidate["durationMs"]) ?? intValue(candidate["duration_ms"]), durationMs >= 0 {
            payload["durationMs"] = durationMs
        }
        if let output = stringValue(from: candidate, keys: CodexRolloutSignals.commandExecutionOutputKeys),
           !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            payload["aggregatedOutput"] = CodexRolloutSignals.sanitizeCommandOutput(output)
        }
        let commandActions = candidate["commandActions"] ?? candidate["command_actions"]
        if let commandActions, JSONSerialization.isValidJSONObject(["commandActions": commandActions]) {
            payload["commandActions"] = commandActions
        }
        return CodexRolloutSignals.CommandExecutionPayloadHelper.encodeJSONObject(payload)
            ?? Self.minimalCompletedCommandExecutionResultJSON
    }

    static func normalizedCommandExecutionStatusWord(_ rawStatus: String?) -> String? {
        guard let rawStatus = rawStatus?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawStatus.isEmpty
        else {
            return nil
        }
        let normalized = rawStatus.lowercased()
        switch normalized {
        case "inprogress", "in_progress", "in-progress", "running", "pending":
            return "running"
        case "declined":
            return "failed"
        default:
            return normalized
        }
    }

    func parseFileChangeLifecycleEvent(method: String, params: [String: Any]) -> ToolLifecycleEvent? {
        let lowerMethod = method.lowercased()
        let isStarted = Self.isItemLifecycleStartedMethod(lowerMethod)
        let isCompleted = Self.isItemLifecycleCompletedMethod(lowerMethod)
        guard isStarted || isCompleted else { return nil }
        guard let candidate = toolItemCandidates(from: params).first(where: { Self.candidateLooksLikeFileChange($0) }) else {
            return nil
        }
        let itemID = stringValue(from: candidate, keys: ["id", "itemId", "item_id"])
        guard let itemID, !itemID.isEmpty else { return nil }
        let invocationID = invocationID(from: itemID)
        let existingState = fileChangeStateByItemID[itemID]
        let argsJSON = applyPatchArgsJSON(from: candidate) ?? existingState?.argsJSON
        let statusInfo = Self.normalizedApplyPatchStatus(
            from: stringValue(from: candidate, keys: ["status"]),
            isCompletedLifecycle: isCompleted
        )
        let resultJSON = applyPatchResultJSON(
            from: candidate,
            accumulatedOutput: existingState?.accumulatedOutput
        )

        if isStarted {
            // A restarted itemID clears any prior terminal marker so deltas are accepted again.
            terminalFileChangeItemIDs.remove(itemID)
            fileChangeStateByItemID[itemID] = FileChangeStreamState(
                itemID: itemID,
                invocationID: invocationID,
                argsJSON: argsJSON,
                latestResultJSON: resultJSON,
                accumulatedOutput: existingState?.accumulatedOutput ?? "",
                status: statusInfo.status
            )
            let dedupKey = toolDedupKey(
                itemID: itemID,
                toolName: "apply_patch",
                argsJSON: argsJSON,
                resultJSON: nil
            )
            return .call(name: "apply_patch", invocationID: invocationID, argsJSON: argsJSON, dedupKey: dedupKey)
        }

        fileChangeStateByItemID.removeValue(forKey: itemID)
        // Mark this itemID as terminal so late output deltas are suppressed.
        terminalFileChangeItemIDs.insert(itemID)
        let dedupKey = toolDedupKey(
            itemID: itemID,
            toolName: "apply_patch",
            argsJSON: argsJSON,
            resultJSON: resultJSON
        )
        return .result(
            name: "apply_patch",
            invocationID: invocationID,
            argsJSON: argsJSON,
            resultJSON: resultJSON,
            isError: statusInfo.isError,
            dedupKey: dedupKey
        )
    }

    func parseFileChangeOutputDeltaEvent(params: [String: Any]) -> ToolLifecycleEvent? {
        let message = (params["msg"] as? [String: Any]) ?? params
        guard let itemID = stringValue(from: message, keys: ["itemId", "item_id", "id"]),
              !itemID.isEmpty
        else {
            return nil
        }
        // Suppress late output deltas for items that have already reached terminal state.
        guard !terminalFileChangeItemIDs.contains(itemID) else {
            return nil
        }
        let invocationID = invocationID(from: itemID)
        let rawOutput = rawStringValue(from: message, keys: ["delta", "output", "text", "message", "content"])
        let sanitizedOutput: String? = rawOutput.map { output in
            let sanitized = CodexRolloutSignals.sanitizeCommandOutput(output)
            if sanitized.isEmpty,
               !output.isEmpty,
               output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return output
            }
            return sanitized
        }

        var state = fileChangeStateByItemID[itemID] ?? FileChangeStreamState(
            itemID: itemID,
            invocationID: invocationID,
            argsJSON: nil,
            latestResultJSON: nil,
            accumulatedOutput: "",
            status: "running"
        )
        if let sanitizedOutput {
            state.accumulatedOutput = CodexRolloutSignals.cappedRunningOutput(state.accumulatedOutput + sanitizedOutput)
        }
        state.status = "running"
        let resultJSON = applyPatchRunningResultJSON(
            from: state.latestResultJSON,
            accumulatedOutput: state.accumulatedOutput,
            status: state.status
        )
        state.latestResultJSON = resultJSON
        fileChangeStateByItemID[itemID] = state
        let dedupKey = toolDedupKey(
            itemID: itemID,
            toolName: "apply_patch",
            argsJSON: state.argsJSON,
            resultJSON: resultJSON
        )
        return .result(
            name: "apply_patch",
            invocationID: state.invocationID,
            argsJSON: state.argsJSON,
            resultJSON: resultJSON,
            isError: false,
            dedupKey: dedupKey
        )
    }

    func applyPatchArgsJSON(from candidate: [String: Any]) -> String? {
        let changePayloads = applyPatchChangePayloads(from: candidate)
        var seenPaths: Set<String> = []
        let paths = changePayloads.compactMap { payload -> String? in
            guard let path = payload["path"] as? String, !path.isEmpty else { return nil }
            guard seenPaths.insert(path).inserted else { return nil }
            return path
        }
        guard !paths.isEmpty || !changePayloads.isEmpty else { return nil }
        var payload: [String: Any] = [
            "change_count": max(changePayloads.count, paths.count)
        ]
        if let first = paths.first {
            payload["path"] = first
        }
        if paths.count > 1 {
            payload["paths"] = paths
        }
        return jsonString(from: payload)
    }

    func applyPatchResultJSON(from candidate: [String: Any], accumulatedOutput: String?) -> String {
        let changePayloads = applyPatchChangePayloads(from: candidate)
        let statusInfo = Self.normalizedApplyPatchStatus(
            from: stringValue(from: candidate, keys: ["status"])
        )
        var payload: [String: Any] = [
            "status": statusInfo.status,
            "changes": changePayloads,
            "change_count": changePayloads.count,
            "summary_only": false
        ]
        if let accumulatedOutput, !accumulatedOutput.isEmpty {
            payload["output"] = accumulatedOutput
        }
        return jsonString(from: payload) ?? "{\"status\":\"\(statusInfo.status)\",\"changes\":[],\"change_count\":0}"
    }

    func applyPatchRunningResultJSON(
        from raw: String?,
        accumulatedOutput: String,
        status: String
    ) -> String {
        var object = JSONDictionaryHelpers.object(from: raw) ?? [:]
        object["status"] = status
        object["summary_only"] = false
        if object["changes"] == nil {
            object["changes"] = []
        }
        if object["change_count"] == nil {
            let changes = object["changes"] as? [Any] ?? []
            object["change_count"] = changes.count
        }
        if !accumulatedOutput.isEmpty {
            object["output"] = accumulatedOutput
        }
        return jsonString(from: object) ?? "{\"status\":\"running\",\"changes\":[],\"change_count\":0}"
    }

    func applyPatchChangePayloads(from candidate: [String: Any]) -> [[String: Any]] {
        let rawChanges = candidate["changes"] as? [Any] ?? []
        return rawChanges.compactMap { rawChange in
            guard let change = rawChange as? [String: Any],
                  let path = stringValue(from: change, keys: ["path"]),
                  let diff = rawStringValue(from: change, keys: ["diff"])
            else {
                return nil
            }
            let kindInfo = Self.normalizedApplyPatchKindAndMovePath(from: change["kind"])
            var payload: [String: Any] = [
                "path": path,
                "kind": kindInfo.kind,
                "diff": diff
            ]
            if let movePath = kindInfo.movePath, !movePath.isEmpty {
                payload["move_path"] = movePath
            }
            return payload
        }
    }

    static func normalizedApplyPatchKindAndMovePath(from raw: Any?) -> (kind: String, movePath: String?) {
        if let raw = raw as? String {
            return (raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), nil)
        }
        if let object = raw as? [String: Any] {
            let kind = JSONDictionaryHelpers.string(object, key: "type")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? "update"
            let movePath = JSONDictionaryHelpers.string(object, key: "movePath") ?? JSONDictionaryHelpers.string(object, key: "move_path")
            return (kind, movePath)
        }
        return ("update", nil)
    }

    static func normalizedApplyPatchStatus(
        from rawStatus: String?,
        isCompletedLifecycle: Bool = false
    ) -> (status: String, isError: Bool?) {
        let normalized = rawStatus?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        switch normalized {
        case "inprogress", "in_progress", "running", "pending":
            return isCompletedLifecycle ? ("success", false) : ("running", false)
        case "completed", "success", "succeeded", "ok":
            return ("success", false)
        case "declined", "rejected":
            return ("declined", true)
        case "cancelled", "canceled", "interrupted", "stopped", "terminated":
            return ("cancelled", true)
        case "failed", "failure", "error":
            return ("failed", true)
        default:
            if isCompletedLifecycle, normalized.isEmpty {
                return ("success", false)
            }
            return (normalized.isEmpty ? "running" : normalized, nil)
        }
    }

    // MARK: - apply_patch Running / Terminal Classification

    static let applyPatchRunningStatusWords: Set<String> = [
        "running", "pending", "in_progress", "inprogress"
    ]

    static let applyPatchTerminalStatusWords: Set<String> = [
        "success", "completed", "succeeded", "ok",
        "declined", "rejected",
        "cancelled", "canceled", "interrupted", "stopped", "terminated",
        "failed", "failure", "error"
    ]

    /// Extracts the `status` field from an apply_patch result JSON string.
    static func applyPatchStatusWord(from raw: String?) -> String? {
        guard let object = JSONDictionaryHelpers.object(from: raw) else { return nil }
        guard let status = (object["status"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !status.isEmpty
        else {
            return nil
        }
        return status
    }

    /// Returns `true` when the apply_patch result JSON indicates a running/in-progress state.
    static func applyPatchResultIndicatesRunning(raw: String?) -> Bool {
        guard let status = applyPatchStatusWord(from: raw) else { return false }
        return applyPatchRunningStatusWords.contains(status)
    }

    /// Returns `true` when the apply_patch result JSON indicates a terminal (completed/failed) state.
    static func applyPatchResultIndicatesTerminal(raw: String?) -> Bool {
        guard let status = applyPatchStatusWord(from: raw) else { return false }
        return applyPatchTerminalStatusWords.contains(status)
    }

    func parseRawMCPToolLifecycleEvent(
        method: String,
        params: [String: Any]
    ) -> ToolLifecycleEvent? {
        let lowerMethod = method.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lowerMethod == "codex/event/mcp_tool_call_begin" || lowerMethod == "codex/event/mcp_tool_call_end" else {
            return nil
        }
        let message = (params["msg"] as? [String: Any]) ?? params
        guard let callID = stringValue(from: message, keys: ["call_id", "callId", "id"]), !callID.isEmpty else {
            return nil
        }
        let invocation = message["invocation"] as? [String: Any] ?? [:]
        var candidate = invocation
        candidate["id"] = callID
        candidate["type"] = "mcpToolCall"
        if let tool = stringValue(from: invocation, keys: ["tool"]), !tool.isEmpty {
            candidate["name"] = tool
        }
        if let server = stringValue(from: invocation, keys: ["server"]), !server.isEmpty {
            candidate["serverName"] = server
        }
        guard let toolName = normalizedToolName(from: candidate) else { return nil }
        let invocationID = invocationID(from: callID)
        let argsJSON = toolArgsJSON(from: candidate)
        if lowerMethod.hasSuffix("_begin") {
            let dedupKey = toolDedupKey(
                itemID: callID,
                toolName: toolName,
                argsJSON: argsJSON,
                resultJSON: nil
            )
            return .call(name: toolName, invocationID: invocationID, argsJSON: argsJSON, dedupKey: dedupKey)
        }
        let resultJSON = jsonString(from: message["result"] ?? [:])
            ?? "{}"
        let isError = CodexRolloutSignals.mcpToolResultIsError(message["result"])
        let dedupKey = toolDedupKey(
            itemID: callID,
            toolName: toolName,
            argsJSON: argsJSON,
            resultJSON: resultJSON
        )
        return .result(
            name: toolName,
            invocationID: invocationID,
            argsJSON: argsJSON,
            resultJSON: resultJSON,
            isError: isError,
            dedupKey: dedupKey
        )
    }

    func parseExecCommandBeginEvent(params: [String: Any]) -> ExecCommandBeginEvent? {
        let message = (params["msg"] as? [String: Any]) ?? params
        guard let callID = stringValue(from: message, keys: ["call_id", "callId", "itemId", "item_id", "id"]),
              !callID.isEmpty
        else {
            return nil
        }
        return ExecCommandBeginEvent(
            invocationID: invocationID(from: callID),
            argsJSON: execCommandArgsJSON(from: message),
            processID: stringValue(from: message, keys: ["process_id", "processId"]),
            dedupKey: callID
        )
    }

    func parseExecCommandOutputDeltaUpdate(params: [String: Any]) -> CommandExecutionRunningUpdate? {
        let message = (params["msg"] as? [String: Any]) ?? params
        guard let callID = stringValue(from: message, keys: ["call_id", "callId", "itemId", "item_id", "id"]),
              !callID.isEmpty
        else {
            return nil
        }
        let chunk = stringValue(from: message, keys: ["chunk"])
        let output = decodeExecCommandOutputChunk(chunk)
            ?? stringValue(from: message, keys: ["delta", "output", "text", "message", "content"])
        let sanitizedOutput = output.map(CodexRolloutSignals.sanitizeCommandOutput)
        let trimmedOutput = sanitizedOutput?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CommandExecutionRunningUpdate(
            invocationID: invocationID(from: callID),
            processID: stringValue(from: message, keys: ["process_id", "processId"]),
            appendedOutput: (trimmedOutput?.isEmpty == false) ? sanitizedOutput : nil
        )
    }

    func parseExecCommandEndEvent(params: [String: Any]) -> ExecCommandEndEvent? {
        let message = (params["msg"] as? [String: Any]) ?? params
        guard let callID = stringValue(from: message, keys: ["call_id", "callId", "itemId", "item_id", "id"]),
              !callID.isEmpty
        else {
            return nil
        }

        let processID = stringValue(from: message, keys: ["process_id", "processId"])
        let exitCode = intValue(message["exit_code"]) ?? intValue(message["exitCode"]) ?? intValue(message["code"])
        let explicitStatus = stringValue(from: message, keys: ["status"])?.lowercased()
        let status: String = {
            if let explicitStatus, !explicitStatus.isEmpty {
                return explicitStatus
            }
            if let exitCode {
                return exitCode == 0 ? "completed" : "failed"
            }
            return "finished"
        }()

        var payload: [String: Any] = [
            "type": "commandExecution",
            "status": status,
            "id": callID
        ]
        if let processID, !processID.isEmpty {
            payload["processId"] = processID
        }
        if let exitCode, exitCode >= 0 {
            payload["exitCode"] = exitCode
        }
        let durationMs: Int? = {
            if let duration = message["duration"] as? [String: Any] {
                let secs = intValue(duration["secs"]) ?? 0
                let nanos = intValue(duration["nanos"]) ?? 0
                let computed = max(0, secs) * 1000 + max(0, nanos) / 1_000_000
                return computed > 0 ? computed : nil
            }
            if let explicit = intValue(message["duration_ms"]) ?? intValue(message["durationMs"]),
               explicit > 0
            {
                return explicit
            }
            return nil
        }()
        if let durationMs {
            payload["durationMs"] = durationMs
        }
        if let output = stringValue(from: message, keys: [
            "aggregated_output", "aggregatedOutput",
            "formatted_output", "formattedOutput",
            "output", "stdout", "stderr",
            "text", "message"
        ]),
            !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            payload["aggregatedOutput"] = CodexRolloutSignals.sanitizeCommandOutput(output)
        }

        let resultJSON = jsonString(from: payload) ?? Self.minimalCompletedCommandExecutionResultJSON
        let isError = Self.commandExecutionEndIsError(exitCode: exitCode, status: status)

        let argsJSON = execCommandArgsJSON(from: message)
        return ExecCommandEndEvent(
            invocationID: invocationID(from: callID),
            argsJSON: argsJSON,
            resultJSON: resultJSON,
            isError: isError,
            processID: processID,
            dedupKey: callID
        )
    }

    static func commandExecutionEndIsError(exitCode: Int?, status: String?) -> Bool? {
        let normalizedStatus = status?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalizedStatus {
        case "failed", "error", "cancelled", "canceled":
            return true
        case "ok", "success", "succeeded", "complete", "completed":
            return false
        default:
            break
        }
        if let exitCode {
            return exitCode != 0
        }
        return nil
    }

    func execCommandArgsJSON(from message: [String: Any]) -> String? {
        var args: [String: Any] = [:]
        if let command = message["command"] as? [Any] {
            let argv = command
                .compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !argv.isEmpty {
                args["argv"] = argv
            }
        }
        if args["argv"] == nil,
           let command = stringValue(from: message, keys: ["command", "cmd"]),
           !command.isEmpty
        {
            args["command"] = command
        }
        if let cwd = stringValue(from: message, keys: ["cwd"]), !cwd.isEmpty {
            args["cwd"] = cwd
        }
        if let processID = stringValue(from: message, keys: ["process_id", "processId"]), !processID.isEmpty {
            args["processId"] = processID
        }
        if args.isEmpty,
           let invocation = message["invocation"] as? [String: Any]
        {
            if let arguments = invocation["arguments"] {
                return jsonString(from: arguments)
            }
            if let command = invocation["command"] as? [Any] {
                let argv = command
                    .compactMap { $0 as? String }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if !argv.isEmpty {
                    args["argv"] = argv
                }
            }
            if let command = stringValue(from: invocation, keys: ["command", "cmd"]), !command.isEmpty {
                args["command"] = command
            }
            if let cwd = stringValue(from: invocation, keys: ["cwd"]), !cwd.isEmpty {
                args["cwd"] = cwd
            }
        }
        guard !args.isEmpty else { return nil }
        return jsonString(from: args)
    }

    func decodeExecCommandOutputChunk(_ chunk: String?) -> String? {
        guard let chunk, !chunk.isEmpty else { return nil }
        guard let data = Data(base64Encoded: chunk),
              let decoded = String(data: data, encoding: .utf8),
              !decoded.isEmpty
        else {
            return chunk
        }
        return decoded
    }

    func parseCommandExecutionRunningUpdateFromNotification(
        params: [String: Any],
        outputKeys: [String]
    ) -> CommandExecutionRunningUpdate? {
        let candidates = toolItemCandidates(from: params)
        var resolvedInvocationID: UUID?
        var resolvedProcessID: String?
        var resolvedOutput: String?
        var sealsAssistantBoundary = false

        for candidate in candidates {
            if resolvedInvocationID == nil {
                let itemID = stringValue(from: candidate, keys: [
                    "itemId", "item_id", "callId", "call_id", "id", "invocationId", "invocation_id"
                ])
                resolvedInvocationID = invocationID(from: itemID)
            }
            if resolvedProcessID == nil {
                resolvedProcessID = stringValue(from: candidate, keys: [
                    "processId", "process_id"
                ])
            }
            if resolvedOutput == nil {
                for key in outputKeys {
                    if let output = stringValue(from: candidate, keys: [key]) {
                        let sanitized = CodexRolloutSignals.sanitizeCommandOutput(output)
                        let trimmed = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            resolvedOutput = sanitized
                            break
                        }
                    }
                }
            }
            if let stdin = rawStringValue(from: candidate, keys: ["stdin"]), stdin.isEmpty {
                sealsAssistantBoundary = true
            }
        }

        guard resolvedInvocationID != nil || (resolvedProcessID?.isEmpty == false) else {
            return nil
        }
        return CommandExecutionRunningUpdate(
            invocationID: resolvedInvocationID,
            processID: resolvedProcessID,
            appendedOutput: resolvedOutput,
            sealsAssistantBoundary: sealsAssistantBoundary
        )
    }

    func invocationID(from rawItemID: String?) -> UUID? {
        CodexRolloutSignals.stableInvocationID(from: rawItemID)
    }

    func toolItemCandidates(from params: [String: Any]) -> [[String: Any]] {
        CodexRolloutSignals.toolItemCandidates(fromParams: params)
    }

    func normalizedTypeString(from candidate: [String: Any]) -> String {
        let raw = stringValue(from: candidate, keys: ["type", "itemType", "item_type"]) ?? ""
        return raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
}
