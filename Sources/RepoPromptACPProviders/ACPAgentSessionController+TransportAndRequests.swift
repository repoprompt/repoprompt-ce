import Darwin
import Foundation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptProcess
import RepoPromptShared

extension ACPAgentSessionController {
    // MARK: - Transport

    func startReaders(stdout: FileHandle, stderr: FileHandle) throws {
        try ReadSourceFDPreflight.validateOpenFD(stdout.fileDescriptor, label: "ACP stdout")
        try ReadSourceFDPreflight.validateOpenFD(stderr.fileDescriptor, label: "ACP stderr")
        let stdoutChannel = FileHandleChunkChannel(adopting: stdout, label: "RepoPrompt.ACP.stdout")
        self.stdoutChannel = stdoutChannel
        stdoutConsumerTask = Task { [weak self] in
            for await chunk in stdoutChannel.stream {
                guard let self, !Task.isCancelled else { break }
                await handleStdoutChunk(chunk)
            }
        }

        let stderrChannel = FileHandleChunkChannel(adopting: stderr, label: "RepoPrompt.ACP.stderr")
        self.stderrChannel = stderrChannel
        stderrConsumerTask = Task { [weak self] in
            for await chunk in stderrChannel.stream {
                guard let self, !Task.isCancelled else { break }
                await handleStderrChunk(chunk)
            }
            if !Task.isCancelled { await self?.handleStderrEOF() }
        }
    }

    func startProcessWaitTask(for observer: ChildProcessExitObserver) {
        Task { [weak self] in
            guard let outcome = await observer.wait(), let self else { return }
            switch outcome {
            case let .exited(status):
                await handleProcessExit(status.normalizedExitCode, timedOut: false)
            case let .failed(error):
                await handleProcessWaitFailure(error)
            }
        }
    }

    /// Revoke the raw stdin descriptor before suspending. Shutdown and failures
    /// join the same cleanup while the observer remains the sole child reaper.
    @discardableResult
    func retireProcess(
        stdinEOFGrace: TimeInterval = 0,
        failure: ControllerError = .transportClosed
    ) -> Task<Void, Never> {
        if let processRetirementTask { return processRetirementTask }
        let finishAfterFailure = state != .closing && state != .closed
        if finishAfterFailure {
            clearAdvertisedCommands()
            failAllPromptSettlementWaiters(with: failure)
            failPendingRequests(with: failure)
            promptImagesSupported = false
        }
        let retiring = process
        let observer = processExitObserver
        process = nil
        processExitObserver = nil
        stdoutConsumerTask?.cancel()
        stderrConsumerTask?.cancel()
        stdoutChannel?.close()
        stderrChannel?.close()
        stdoutChannel = nil
        stderrChannel = nil
        stdoutConsumerTask = nil
        stderrConsumerTask = nil
        retiring?.stdin?.closeFile()
        let group = retiring?.processGroupID
        // Revoking the process also fences its exit callback. This task owns finalization
        // for every retirement path, including failures during bootstrap or an idle session.
        let retirement = Task {
            await oracleRequestContext?.heartbeat?.stop()
            if let observer {
                if stdinEOFGrace > 0 {
                    // Let the child read session/cancel and exit on stdin EOF.
                    _ = await observer.wait(timeout: stdinEOFGrace)
                }
                await ProcessTermination.terminateObservedProcessFamily(observer: observer, processGroupID: group)
            }
            await expectedPIDRegistration?.value
            await clearExpectedAgentPIDIfNeeded()
            await cleanupLaunchArtifacts()
            await host.finishControllerResources()
            if finishAfterFailure { finishEventsIfNeeded() }
        }
        processRetirementTask = retirement
        return retirement
    }

    func handleStdoutChunk(_ data: Data) {
        stdoutByteCount += data.count
        stdoutFramer.feed(data) { lineData in
            guard processRetirementTask == nil, state != .closing, state != .closed else { return }
            handleJSONLine(lineData)
        }
    }

    func handleStderrChunk(_ data: Data) {
        stderrFramer.feed(data) { handleStderrLine($0) }
    }

    func handleStderrEOF() {
        guard state != .closing, state != .closed else { return }
        stderrFramer.flush { handleStderrLine($0) }
    }

    func handleStderrLine(_ lineData: Data) {
        guard
            let trimmed = trimmedASCIIWhitespace(lineData),
            let rawText = String(data: trimmed, encoding: .utf8),
            !rawText.isEmpty
        else { return }
        let text = Self.strippingANSIEscapeSequences(from: rawText)
        guard !text.isEmpty else { return }
        stderrLineCount += 1
        if let grace = openCodeLimitGrace {
            if let sessionID, state == .promptRunning, let key = pendingOpenCodePromptKey,
               pendingRequests[key]?.timeoutTask == nil,
               let halt = OpenCodeACPPromptLimit.processorHaltDate(text, sessionID: sessionID),
               halt > (lastOpenCodePromptProgress ?? .distantPast)
            {
                armOpenCodePromptLimit(for: key, after: grace)
            }
            // Opted-in OpenCode logging can contain private provider bodies.
            return
        }
        let disposition = provider.stderrLineDisposition(text)
        guard disposition != .discard else { return }
        if oracleRequestContext?.suppressSensitiveDiagnostics != true {
            lastStderrPreview = Self.truncatedDiagnosticPreview(text)
            recordActivePromptStderrLine(text)
            diagnose(.stderrLine(text))
        }
        guard disposition == .transcript else { return }
        emit(.stream(AIStreamResult(type: "system", text: text)))
    }

    /// CLI providers log with terminal colors; ANSI escape sequences would render as raw
    /// `[2m…[0m` artifacts in the transcript.
    static func strippingANSIEscapeSequences(from text: String) -> String {
        guard text.contains("\u{1B}") else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var iterator = text.makeIterator()
        while let character = iterator.next() {
            guard character == "\u{1B}" else {
                result.append(character)
                continue
            }
            // Skip a CSI sequence: ESC [ parameters…final-byte (@–~).
            guard let opener = iterator.next(), opener == "[" else { continue }
            while let byte = iterator.next() {
                if ("@" ... "~").contains(byte) {
                    break
                }
            }
        }
        return result
    }

    /// The caller must first route server requests and exhaust owned-request correlation.
    /// Known maintenance replies are ignored regardless of their payload or protocol version.
    package nonisolated static func isRecognizedUnmatchedResponse(
        _ json: [String: Any],
        provider: any ACPAgentProvider
    ) -> Bool {
        guard let id = json["id"] as? String, !json.keys.contains("method") else { return false }
        return provider.recognizesUnmatchedResponseID(id)
    }

    func handleJSONLine(_ lineData: Data) {
        guard let trimmed = trimmedASCIIWhitespace(lineData), !trimmed.isEmpty else { return }
        let suppressSensitive = oracleRequestContext?.suppressSensitiveDiagnostics == true
        stdoutLineCount += 1
        if !suppressSensitive {
            let rawLine = String(data: trimmed, encoding: .utf8) ?? "<non-utf8>"
            lastStdoutPreview = Self.truncatedDiagnosticPreview(rawLine)
            diagnose(.inboundJSON(rawLine))
        }
        guard let json = try? JSONSerialization.jsonObject(with: trimmed) as? [String: Any] else {
            invalidACPLineCount += 1
            if suppressSensitive {
                handleProtocolViolation("Invalid ACP JSON line (\(trimmed.count) bytes).")
            } else {
                let preview = String(data: trimmed.prefix(300), encoding: .utf8) ?? "<non-utf8>"
                lastInvalidACPLinePreview = Self.truncatedDiagnosticPreview(preview)
                diagnose(.invalidJSON(preview))
                handleProtocolViolation("Invalid ACP JSON line: \(preview)")
            }
            return
        }
        #if DEBUG
            captureRawACPEvent(kind: "jsonrpc.inbound", payload: json)
        #endif
        inboundMessageSequence &+= 1
        let messageSequence = inboundMessageSequence

        if let id = parseJSONRPCID(json["id"]) {
            if let method = json["method"] as? String {
                handleServerRequest(id: id, method: method, params: json["params"] as? [String: Any] ?? [:])
                return
            }
            for storageKey in candidateStorageKeys(for: id) {
                if retiredPromptRequestKeys.remove(storageKey) != nil { return }
                guard let pendingRequest = pendingRequests.removeValue(forKey: storageKey) else { continue }
                if supersededPromptRequestKey == storageKey { supersededPromptRequestKey = nil }
                if activePromptRequestKey == storageKey { activePromptRequestKey = nil }
                pendingRequest.timeoutTask?.cancel()
                let directSelection = pendingRequest.method == "session/set_model" ? provider as? ACPDirectSessionModelProvider : nil
                if directSelection != nil, json["result"] != nil, json["error"] != nil {
                    pendingRequest.continuation.resume(throwing: ControllerError.protocolViolation(
                        "session/set_model returned both result and error"
                    ))
                    return
                }
                if let result = json["result"] as? [String: Any] {
                    pendingRequest.continuation.resume(returning: RequestResponse(
                        result: result,
                        inboundSequence: messageSequence
                    ))
                } else if let error = json["error"] as? [String: Any] {
                    if pendingRequest.method == "session/prompt", openCodeLimitGrace != nil,
                       OpenCodeACPPromptLimit.matchesResponseError(error)
                    {
                        pendingRequest.continuation.resume(throwing: OpenCodeACPPromptLimit.rateLimitOrQuota)
                        return
                    }
                    let message = Self.responseErrorMessage(from: error)
                    let code = Self.responseErrorCode(from: error)
                    let codeText = code.map { " code=\($0)" } ?? ""
                    if oracleRequestContext?.suppressSensitiveDiagnostics == true {
                        diagnose(.info("ACP request \(pendingRequest.method) failed\(codeText)."))
                    } else {
                        diagnose(.info("ACP request \(pendingRequest.method) failed\(codeText): \(message)"))
                    }
                    if let rejection = directSelection?.directModelSelectionRejection(forResponseError: error) {
                        pendingRequest.continuation.resume(throwing: rejection)
                    } else if pendingRequest.method == "session/prompt",
                              let preserved = provider.sessionPreservingPromptFailure(forResponseError: error)
                    {
                        // Latched before the prompt's catch runs, so a steer arriving in between
                        // cannot send session/cancel for a turn the provider already ended.
                        lastPromptFailurePreservedSession = true
                        pendingRequest.continuation.resume(throwing: preserved)
                    } else {
                        pendingRequest.continuation.resume(throwing: ControllerError.requestFailed(message, code: code))
                    }
                } else {
                    pendingRequest.continuation.resume(throwing: ControllerError.protocolViolation("Missing result/error for request \(id.displayValue)"))
                }
                return
            }
            if let retiredOpenCodePromptKey, candidateStorageKeys(for: id).contains(retiredOpenCodePromptKey) {
                return
            }
            if Self.isRecognizedUnmatchedResponse(json, provider: provider) {
                log("Ignored provider-recognized unmatched ACP response provider=\(provider.providerID.rawValue) id=\(id.displayValue).")
                return
            }
            if !suppressSensitive {
                let rawLine = String(data: trimmed, encoding: .utf8) ?? "<non-utf8>"
                diagnose(.unmatchedResponse(id: id.displayValue, line: rawLine))
            }
            handleProtocolViolation("Received unmatched ACP response id \(id.displayValue).")
        }

        if let method = json["method"] as? String {
            handleNotification(
                method: method,
                params: json["params"] as? [String: Any] ?? [:],
                inboundSequence: messageSequence
            )
        } else if provider.providerID == .antigravity {
            emitQuietSemanticUncertaintyIfCurrent(params: [:])
        }
    }

    func handleServerRequest(id: JSONRPCID, method: String, params: [String: Any]) {
        switch method {
        case "session/request_permission":
            handlePermissionRequest(id: id, params: params)
        default:
            if provider.providerID == .antigravity {
                emitQuietSemanticUncertaintyIfCurrent(params: params)
            }
            do {
                try sendJSONLine([
                    "jsonrpc": "2.0",
                    "id": id.jsonValue,
                    "error": [
                        "code": -32601,
                        "message": "Unsupported ACP client method: \(method)"
                    ]
                ])
            } catch {
                log("Failed to reject unsupported ACP request \(method): \(error.localizedDescription)")
            }
        }
    }

    func handleNotification(method: String, params: [String: Any], inboundSequence: UInt64) {
        guard antigravityHeadlessTools?.violation == nil else { return }
        guard method == "session/update" else {
            emitQuietSemanticUncertaintyIfCurrent(params: params)
            return
        }
        #if DEBUG
            captureRawACPEvent(
                kind: "session.update.params",
                payload: [
                    "method": method,
                    "params": params
                ]
            )
        #endif
        guard let update = params["update"] as? [String: Any] else {
            if provider.providerID == .antigravity,
               sessionID == nil || params["sessionId"] as? String == nil || params["sessionId"] as? String == sessionID
            {
                antigravityToolInventoryUncertain = true
            }
            emitQuietSemanticUncertaintyIfCurrent(params: params)
            return
        }
        let sessionID = (params["sessionId"] as? String) ?? sessionID ?? ""
        #if DEBUG
            captureRawACPEvent(
                kind: "session.update.raw",
                payload: [
                    "sessionId": sessionID,
                    "update": update
                ]
            )
        #endif

        // Captured before load-replay suppression and normalization (which drops the update): a
        // replayed advertisement still describes the commands this live session accepts.
        if (update["sessionUpdate"] as? String)?.lowercased() == "available_commands_update" {
            recordAdvertisedCommands(paramsSessionID: params["sessionId"] as? String, update: update)
        }

        let antigravityToolUpdate = provider.providerID == .antigravity
            && (hasAntigravityToolFields(update) || ["tool_call", "tool_call_update"].contains((update["sessionUpdate"] as? String)?.lowercased() ?? ""))
        if antigravityToolUpdate,
           let violation = antigravityHeadlessTools?.check(
               update, forCurrentSession: self.sessionID != nil && params["sessionId"] as? String == self.sessionID
           )
        {
            handleProtocolViolation(violation)
            return
        }
        let neutralAntigravityUpdate = provider.providerID == .antigravity
            && !antigravityToolUpdate && isAntigravityNeutralRawUpdate(update, incomingSessionID: params["sessionId"] as? String)
        if provider.providerID == .antigravity, !antigravityToolUpdate, !neutralAntigravityUpdate {
            emitQuietSemanticUncertaintyIfCurrent(params: params, rejectedUpdate: update["sessionUpdate"] as? String)
        }
        if update["sessionUpdate"] as? String == "config_option_update",
           provider.providerID != .antigravity || update["toolCallId"] == nil
        {
            if provider.providerID == .antigravity, !neutralAntigravityUpdate {
                if antigravityToolUpdate || suppressSessionLoadReplayUpdates {
                    antigravityToolInventoryUncertain = true
                }
                if antigravityToolUpdate {
                    emitQuietSemanticUncertaintyIfCurrent(params: params)
                }
            }
            handleConfigOptionUpdateNotification(
                paramsSessionID: params["sessionId"] as? String,
                update: update,
                inboundSequence: inboundSequence
            )
            return
        }

        // Administrative metadata has its own session/retirement fences and may arrive while
        // bootstrap has not installed sessionID yet. Quiet semantic ingress must not discard it.
        if provider.providerID == .devin,
           let currentSession = self.sessionID,
           let incomingSession = params["sessionId"] as? String, incomingSession != currentSession { return }

        if antigravityToolUpdate {
            noteAntigravityToolInventory(update, incomingSessionID: params["sessionId"] as? String)
        }
        let suppressReplay = shouldSuppressSessionLoadReplayUpdate(update)
            || (
                provider.providerID == .antigravity && suppressSessionLoadReplayUpdates
                    && update["sessionUpdate"] as? String == "current_mode_update"
                    && neutralAntigravityUpdate
            )
        if provider.providerID == .antigravity, suppressSessionLoadReplayUpdates, !suppressReplay {
            // Configuration updates were handled above. An unclassifiable replay may be an
            // incomplete tool update, so dropping it cannot establish an empty inventory.
            antigravityToolInventoryUncertain = true
        }
        if suppressReplay {
            #if DEBUG
                captureRawACPEvent(
                    kind: "session.update.suppressed",
                    payload: [
                        "sessionId": sessionID,
                        "reason": "session_load_replay",
                        "update": update
                    ]
                )
            #endif
            return
        }

        if provider.providerID == .devin, let toolCallID = update["toolCallId"] as? String {
            switch update["sessionUpdate"] as? String {
            case "tool_call":
                if recentDevinToolCalls[toolCallID] == nil {
                    recentDevinToolCallIDs.append(toolCallID)
                }
                recentDevinToolCalls[toolCallID] = update
                if recentDevinToolCallIDs.count > 64 {
                    recentDevinToolCalls.removeValue(forKey: recentDevinToolCallIDs.removeFirst())
                }
            case "tool_call_update":
                if let status = update["status"] as? String,
                   ["completed", "failed", "cancelled"].contains(status)
                {
                    recentDevinToolCalls.removeValue(forKey: toolCallID)
                    recentDevinToolCallIDs.removeAll { $0 == toolCallID }
                } else if update["title"] != nil || update["kind"] != nil || update["_meta"] != nil {
                    if recentDevinToolCalls[toolCallID] != nil {
                        recentDevinToolCalls[toolCallID] = update
                    }
                } else if let rawInput = update["rawInput"] {
                    recentDevinToolCalls[toolCallID]?["rawInput"] = rawInput
                }
            default:
                break
            }
        }

        if openCodeLimitGrace != nil, self.sessionID == params["sessionId"] as? String {
            if retiredOpenCodePromptKey != nil { return }
            updateOpenCodePromptLimit(from: update)
        }
        var normalizedEvents = provider.normalizeSessionUpdate(update, sessionID: sessionID)
        if antigravityToolUpdate, activePromptTurnID != nil,
           !normalizedEvents.contains(where: { event in
               guard case let .stream(result) = event else { return false }
               return result.type == "tool_call" || result.type == "tool_result"
           })
        {
            // Every raw tool update vetoes zero-tool qualification, even if normalization drops it.
            normalizedEvents.insert(.stream(AIStreamResult(type: "event", text: nil)), at: 0)
        }
        // A title can be buffered after load or warm stream preparation, before prompt start.
        // Require the same complete, session-attributed administrative update on both paths.
        if neutralAntigravityUpdate, self.sessionID != nil,
           update["sessionUpdate"] as? String == "session_info_update",
           normalizedEvents.count == 1, case var .stream(result) = normalizedEvents[0], result.type == "status"
        {
            result.antigravityQuietEvidence = .sessionInfo
            normalizedEvents[0] = .stream(result)
        }
        #if DEBUG
            captureNormalizedACPEvents(normalizedEvents, sessionID: sessionID, sourceUpdate: update)
        #endif
        recordActivePromptTraceUpdate(sourceUpdate: update, normalizedEvents: normalizedEvents)
        for event in normalizedEvents {
            if provider.providerID == .devin, case let .stream(result) = event,
               result.type == "event", result.text == nil,
               activePromptTurnID == nil || suppressSessionLoadReplayUpdates { continue }
            if shouldSuppressACPEvent(event) {
                continue
            }
            emit(event)
        }
    }

    private func hasAntigravityToolFields(_ update: [String: Any]) -> Bool {
        ["toolCallId", "toolCall", "toolName", "rawInput", "rawOutput", "args", "isError", "status"].contains { update[$0] != nil }
    }

    private func isAntigravityNeutralRawUpdate(_ update: [String: Any], incomingSessionID: String?) -> Bool {
        let loadingSessionID: String? = if suppressSessionLoadReplayUpdates, case let .load(existingSessionID) = sessionConfiguration.mode {
            existingSessionID
        } else {
            nil
        }
        guard let expectedSessionID = sessionID ?? loadingSessionID, incomingSessionID == expectedSessionID,
              !hasAntigravityToolFields(update), let kind = update["sessionUpdate"] as? String else { return false }
        switch kind {
        case "agent_message_chunk", "agent_thought_chunk":
            return update.keys.allSatisfy { ["sessionUpdate", "content", "messageId", "messageID"].contains($0) }
                && ACPRuntimeEventParsing.isCompleteTextContent(update["content"])
                && (update["messageId"] == nil || update["messageId"] is String)
                && (update["messageID"] == nil || update["messageID"] is String)
        case "current_mode_update":
            return suppressSessionLoadReplayUpdates && update.keys.allSatisfy { ["sessionUpdate", "currentModeId"].contains($0) }
                && (update["currentModeId"] as? String)?.isEmpty == false
        case "session_info_update":
            return update.keys.allSatisfy { ["sessionUpdate", "title", "updatedAt"].contains($0) }
                && (update["title"] == nil || update["title"] is String)
                && (update["updatedAt"] == nil || update["updatedAt"] is String)
        case "available_commands_update":
            return update.keys.allSatisfy { ["sessionUpdate", "availableCommands"].contains($0) }
                && (update["availableCommands"] as? [[String: Any]])?.allSatisfy {
                    $0["name"] is String && $0["description"] is String
                } == true
        case "usage_update":
            if let metadata = update["_meta"] {
                return update.count == 4 && isTokenCount(update["used"]) && isTokenCount(update["size"])
                    && isAntigravityTurnUsage(metadata)
            }
            return update.keys.allSatisfy { ["sessionUpdate", "used", "size", "cost"].contains($0) }
                && (update["used"] != nil || update["size"] != nil || update["cost"] != nil)
                && (update["used"] == nil || isTokenCount(update["used"]))
                && (update["size"] == nil || isTokenCount(update["size"]))
                && (update["cost"] == nil || isAntigravityUsageCost(update["cost"]))
        case "config_option_update":
            guard update.keys.allSatisfy({ ["sessionUpdate", "configOptions"].contains($0) }),
                  let options = update["configOptions"] as? [[String: Any]] else { return false }
            if case .malformed = parseModernModeSnapshot(fromConfigOptions: options) {
                return false
            }
            return true
        default:
            return false
        }
    }

    /// agy 1.5.32 reports final usage separately from its prompt response. Only this
    /// closed accounting shape may pass without a semantic activity event.
    private func isAntigravityTurnUsage(_ value: Any) -> Bool {
        guard let metadata = value as? [String: Any], metadata.count == 1,
              let antigravity = metadata["antigravity"] as? [String: Any], antigravity.count == 1,
              let usage = antigravity["turnUsage"] as? [String: Any] else { return false }
        let counters = ["inputTokens", "outputTokens", "cachedReadTokens", "cachedWriteTokens", "thoughtTokens", "totalTokens"]
        return usage.count == counters.count && counters.allSatisfy { isTokenCount(usage[$0]) }
    }

    private func isAntigravityUsageCost(_ value: Any?) -> Bool {
        guard let cost = value as? [String: Any], cost.count == 2,
              let currency = cost["currency"] as? String, !currency.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let amount = cost["amount"] as? NSNumber, CFGetTypeID(amount) != CFBooleanGetTypeID() else { return false }
        return amount.doubleValue.isFinite && amount.doubleValue >= 0
    }

    private func isTokenCount(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let count = number as? Int, count >= 0 else { return false }
        return ["i", "q", "s", "l"].contains(String(cString: number.objCType))
    }

    private func noteAntigravityToolInventory(_ update: [String: Any], incomingSessionID: String?) {
        let status = update["status"] as? String
        // session/load already names its target, even before bootstrap publishes the live ID.
        // Preserve the live identity fence for configuration and other session-scoped events.
        let loadingSessionID: String? = if suppressSessionLoadReplayUpdates, case let .load(existingSessionID) = sessionConfiguration.mode {
            existingSessionID
        } else {
            nil
        }
        guard let inventorySessionID = sessionID ?? loadingSessionID else {
            antigravityToolInventoryUncertain = true
            return
        }
        if let incomingSessionID, incomingSessionID != inventorySessionID {
            if loadingSessionID != nil {
                antigravityToolInventoryUncertain = true
            }
            return
        }
        guard incomingSessionID != nil, let id = update["toolCallId"] as? String,
              ["tool_call", "tool_call_update"].contains(update["sessionUpdate"] as? String ?? ""),
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              update["status"] == nil || status != nil
        else {
            antigravityToolInventoryUncertain = true
            return
        }
        let key = Data(id.utf8)
        switch status {
        case "completed", "failed", "cancelled": antigravityOpenToolIDs.remove(key)
        default:
            if status == nil || ACPDefaultSessionUpdateNormalizer.durableLifecycleStatus(from: status) != nil {
                if antigravityOpenToolIDs.contains(key) || antigravityOpenToolIDs.count < 256 {
                    antigravityOpenToolIDs.insert(key)
                } else {
                    antigravityToolInventoryUncertain = true
                }
            } else {
                antigravityToolInventoryUncertain = true
            }
        }
    }

    private func emitQuietSemanticUncertaintyIfCurrent(params: [String: Any], rejectedUpdate: String? = nil) {
        guard provider.providerID == .devin || provider.providerID == .antigravity,
              activePromptTurnID != nil,
              !suppressSessionLoadReplayUpdates else { return }
        if provider.providerID == .devin, let incomingSession = params["sessionId"] as? String, incomingSession != sessionID {
            return
        }
        var event = AIStreamResult(type: "event", text: nil)
        event.antigravityQuietEvidence = switch rejectedUpdate {
        case "usage_update": .rejectedUsage
        case "agent_message_chunk": .rejectedMessage
        case "agent_thought_chunk": .rejectedThought
        case "session_info_update": .rejectedTitle
        case "available_commands_update": .rejectedCommands
        case "config_option_update": .rejectedConfig
        case "current_mode_update": .rejectedMode
        default: nil
        }
        emit(.stream(event))
    }

    /// Replaces the advertised command list for the notification's own session. An update without a
    /// session ID is ignored; one with a malformed list advertises nothing. Once a session is open, an update
    /// naming any other session (for example a late one for a session this controller moved off) is
    /// ignored rather than allowed to replace the open session's list.
    func recordAdvertisedCommands(paramsSessionID: String?, update: [String: Any]) {
        // Without a session ID the update cannot be attributed to any session, so it changes nothing.
        guard let paramsSessionID, !paramsSessionID.isEmpty else { return }
        if let sessionID, sessionID != paramsSessionID {
            return
        }
        // A retired controller never advertises again, whatever arrives after it failed.
        switch state {
        case .failed, .closing, .closed:
            return
        case .idle, .launching, .initialized, .openingSession, .sessionOpen, .promptRunning:
            break
        }
        guard let commands = update["availableCommands"] as? [Any] else {
            advertisedCommandsState.withLock { $0 = AdvertisedCommands(sessionID: paramsSessionID, names: []) }
            return
        }
        var names = Set<String>()
        for case let command as [String: Any] in commands {
            guard var name = (command["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                continue
            }
            if name.hasPrefix("/") { name.removeFirst() }
            if !name.isEmpty { names.insert(name) }
        }
        let snapshot = AdvertisedCommands(sessionID: paramsSessionID, names: names)
        advertisedCommandsState.withLock { $0 = snapshot }
    }

    func clearAdvertisedCommands() {
        advertisedCommandsState.withLock { $0 = nil }
    }

    func shouldSuppressACPEvent(_: NormalizedAgentRuntimeEvent) -> Bool {
        false
    }

    func shouldSuppressSessionLoadReplayUpdate(_ update: [String: Any]) -> Bool {
        guard suppressSessionLoadReplayUpdates,
              let sessionUpdate = (update["sessionUpdate"] as? String)?.lowercased()
        else {
            return false
        }
        switch sessionUpdate {
        case "user_message_chunk", "agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update", "session_info_update", "available_commands_update", "plan", "usage_update":
            return true
        default:
            return false
        }
    }

    func handlePermissionRequest(id: JSONRPCID, params: [String: Any]) {
        switch state {
        case .failed, .closing, .closed:
            return
        default:
            break
        }
        if provider.providerID == .antigravity {
            // Permission handling can return before producing an approval event.
            emitQuietSemanticUncertaintyIfCurrent(params: params)
            if var toolCall = params["toolCall"] as? [String: Any] {
                toolCall["sessionUpdate"] = "tool_call"
                noteAntigravityToolInventory(toolCall, incomingSessionID: params["sessionId"] as? String)
            } else {
                antigravityToolInventoryUncertain = true
            }
        }
        // A duplicate live wire ID is ambiguous even if it would be auto-approved.
        guard pendingPermissionRequests[id.storageKey] == nil else {
            handleProtocolViolation("Duplicate active ACP permission request ID")
            return
        }
        guard
            let sessionID = params["sessionId"] as? String,
            let toolCall = params["toolCall"] as? [String: Any]
        else {
            return
        }

        let toolCallID = (toolCall["toolCallId"] as? String) ?? UUID().uuidString
        let cachedToolCall = recentDevinToolCalls[toolCallID] ?? [:]
        var resolvedToolCall = cachedToolCall
        resolvedToolCall.merge(toolCall) { _, requestValue in requestValue }
        // Cached tool-call fields are presentation context, never approval authority.
        // Discard them when the permission request supplies contradictory details.
        let identityKeys = ["title", "kind", "rawInput", "_meta"]
        let requestSuppliesIdentity = identityKeys.contains { toolCall[$0] != nil }
        let identityDiverges = identityKeys.contains { key in
            guard let requestValue = toolCall[key] else { return false }
            guard let cachedValue = cachedToolCall[key] else { return true }
            return serializeJSON(requestValue) != serializeJSON(cachedValue)
        }
        if requestSuppliesIdentity, identityDiverges {
            resolvedToolCall = toolCall
        }
        let toolTitle = (resolvedToolCall["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let toolKind = (resolvedToolCall["kind"] as? String)?.lowercased()
        let rawInputJSON = serializeJSON(resolvedToolCall["rawInput"])
        let optionDictionaries = params["options"] as? [[String: Any]] ?? []
        let options = optionDictionaries.compactMap { optionDictionary -> PermissionOption? in
            guard
                let optionID = optionDictionary["optionId"] as? String,
                let kind = optionDictionary["kind"] as? String
            else { return nil }
            return PermissionOption(
                optionID: optionID,
                kind: kind,
                name: optionDictionary["name"] as? String
            )
        }

        let plainAllowOptionID = preferredAllowOptionID(for: options, sessionScoped: false)
        let plainAllowOptions = options.filter { $0.optionID == plainAllowOptionID }
        let sessionApprovalScope: AgentApprovalSessionScope? = switch provider.providerID {
        case .antigravity:
            // ACP tool kinds and names describe an invocation; neither provides a reusable grant scope.
            .oneTime
        case .grokBuild:
            normalizedPermissionOptionValue(preferredAllowOptionID(for: options, sessionScoped: true)) == "allow-edits-session"
                ? .editsSession : .oneTime
        case .cursor, .devin, .openCode:
            nil
        }
        let approvalID = UUID().uuidString
        let request = AgentApprovalRequest(
            requestID: .acp(approvalID),
            method: "session/request_permission",
            kind: approvalKind(for: toolKind),
            threadID: sessionID,
            turnID: sessionID,
            itemID: toolCallID,
            reason: toolTitle,
            command: rawInputJSON,
            cwd: sessionConfiguration.workingDirectory,
            overseerOneTimeAllowAvailable: host.permissionOneTimeAllow(
                options: options.map { (optionID: $0.optionID, kind: $0.kind) },
                providerID: provider.providerID
            ) != nil,
            plainApproveAvailable: host.permissionOneTimeAllow(
                options: plainAllowOptions.map { (optionID: $0.optionID, kind: $0.kind) },
                providerID: provider.providerID
            ) != nil,
            sessionApprovalScope: sessionApprovalScope,
            details: approvalDetails(
                toolTitle: toolTitle,
                toolKind: toolKind,
                rawInputJSON: rawInputJSON,
                options: options
            )
        )

        // Supported ACP contracts do not authenticate tool metadata as an invocation
        // of our injected RepoPrompt server. Names, titles, arguments, and `_meta`
        // (including Devin's cognition.ai/toolName) therefore require manual approval.
        // Automatic selection requires the user's explicit full-access setting.
        if let optionID = fullAccessAutoApprovalOptionID(for: options) {
            do {
                try sendPermissionSelectionResponse(id: id, optionID: optionID)
                log("Auto-approved ACP permission request for \(toolTitle ?? toolCallID) via \(provider.providerID.rawValue) option \(optionID)")
                return
            } catch {
                log("Failed to auto-approve ACP permission request for \(toolTitle ?? toolCallID) via \(provider.providerID.rawValue): \(error.localizedDescription)")
            }
        }

        pendingPermissionRequests[id.storageKey] = PendingPermissionRequest(
            rpcID: id,
            options: options,
            request: request
        )
        permissionStorageKeyByApprovalID[approvalID] = id.storageKey
        emit(.approvalRequested(request))
    }

    func handleProcessExit(_ exitCode: Int32, timedOut: Bool) async {
        guard process != nil else { return }
        if state != .closing, state != .closed, let stderrConsumerTask {
            // Process termination can overtake the final pipe data. Drain through the
            // existing reader, but do not hang if a descendant inherited the stderr FD.
            let completion = AsyncStream<Void>.makeStream()
            let drain = Task {
                await stderrConsumerTask.value
                completion.continuation.finish()
            }
            let timeout = Task {
                try? await Task.sleep(for: .milliseconds(250))
                completion.continuation.finish()
            }
            for await _ in completion.stream {}
            drain.cancel()
            timeout.cancel()
        }
        guard process != nil, state != .closing, state != .closed else { return }

        // EOF may be held open by a descendant even though the exited process's
        // final unterminated diagnostic is already buffered by our reader.
        handleStderrEOF()

        var message = timedOut
            ? "ACP process timed out."
            : "ACP process exited unexpectedly with code \(exitCode)."
        if let lastStderrPreview {
            message += " Last stderr line: `\(lastStderrPreview)`."
        }
        if state == .promptRunning || !didEmitTerminal {
            emit(.stream(AIStreamResult(type: "error", text: message)))
            emitTerminal(state: .failed, errorText: message)
        }

        let failure: ControllerError = lastStderrPreview != nil
            ? .requestFailed(message)
            : .transportClosed
        state = .failed
        await retireProcess(failure: failure).value
    }

    func handleProcessWaitFailure(_ error: Error) async {
        guard process != nil, state != .closing, state != .closed else { return }

        let message = "ACP process termination observation failed: \(error.localizedDescription)"
        if state == .promptRunning || !didEmitTerminal {
            emit(.stream(AIStreamResult(type: "error", text: message)))
            emitTerminal(state: .failed, errorText: message)
        }

        state = .failed
        await retireProcess().value
    }

    func registerExpectedAgentPIDIfNeeded(_ pid: pid_t) async {
        guard let clientName = mcpClientNameHint else { return }
        // Retirement can start during host registration. Clear only after the host
        // has actually installed the PID, even if shutdown wins the race.
        let registration = Task {
            await host.registerExpectedAgentPID(pid, clientName: clientName, runID: expectedMCPRunID)
            registeredExpectedAgentPID = pid
            log("Registered expected MCP parent PID \(pid) for \(clientName) runID=\(expectedMCPRunID?.uuidString ?? "nil")")
        }
        expectedPIDRegistration = registration
        await registration.value
        expectedPIDRegistration = nil
    }

    func clearExpectedAgentPIDIfNeeded() async {
        guard let registeredExpectedAgentPID, let clientName = mcpClientNameHint else { return }
        await host.clearExpectedAgentPID(registeredExpectedAgentPID, clientName: clientName, runID: expectedMCPRunID)
        self.registeredExpectedAgentPID = nil
        log("Cleared expected MCP parent PID for \(clientName) runID=\(expectedMCPRunID?.uuidString ?? "nil")")
    }

    // MARK: - Requests

    func openSession() async throws -> OpenSessionResult {
        switch sessionConfiguration.mode {
        case .new:
            return try await openNewSession()
        case let .load(existingSessionID):
            guard loadSessionSupported else {
                suppressSessionLoadReplayUpdates = false
                throw ControllerError.requestFailed("ACP runtime does not support session/load for existing session \(existingSessionID).")
            }
            do {
                suppressSessionLoadReplayUpdates = true
                defer { suppressSessionLoadReplayUpdates = false }
                beginOpeningSessionConfiguration()
                log("Starting ACP session/load mcpServers=\(sessionConfiguration.mcpServers.count)")
                diagnose(.phaseStarted("session/load"))
                let requestResponse = try await sendRequestResponse(
                    method: "session/load",
                    params: sessionOpenParams(existingSessionID: existingSessionID)
                )
                let response = requestResponse.result
                applyOpenedSessionConfiguration(
                    from: response,
                    sessionID: existingSessionID,
                    inboundSequence: requestResponse.inboundSequence
                )
                diagnose(.phaseCompleted("session/load"))
                log("Completed ACP session/load sessionID=\(existingSessionID)")
                let identity = ACPProviderSessionIdentity(
                    providerID: provider.providerID,
                    runtimeSessionID: existingSessionID,
                    loadSessionID: existingSessionID,
                    loadSessionIDConfidence: .verified
                )
                providerSessionIdentity = identity
                return OpenSessionResult(
                    sessionID: existingSessionID,
                    providerSessionIdentity: identity,
                    invalidatedResumeSessionID: nil
                )
            } catch {
                suppressSessionLoadReplayUpdates = false
                log("ACP session/load failed for \(existingSessionID): \(error.localizedDescription)")
                if shouldFallbackToNewSessionAfterLoadFailure(error, existingSessionID: existingSessionID) {
                    // The failed load and fresh session are different inventory authorities.
                    antigravityOpenToolIDs.removeAll()
                    antigravityToolInventoryUncertain = false
                    fallbackResumeSessionIDForPromptClearing = existingSessionID
                    log("Falling back to ACP session/new after missing \(provider.providerID.rawValue) session \(existingSessionID)")
                    diagnose(.info("ACP session/load could not find \(provider.providerID.rawValue) session \(existingSessionID); opening a fresh session."))
                    let fresh = try await openNewSession()
                    return OpenSessionResult(
                        sessionID: fresh.sessionID,
                        providerSessionIdentity: fresh.providerSessionIdentity,
                        invalidatedResumeSessionID: existingSessionID
                    )
                }
                throw error
            }
        }
    }

    func openNewSession() async throws -> OpenSessionResult {
        suppressSessionLoadReplayUpdates = false
        beginOpeningSessionConfiguration()
        log("Starting ACP session/new mcpServers=\(sessionConfiguration.mcpServers.count)")
        diagnose(.phaseStarted("session/new"))
        let requestResponse = try await sendRequestResponse(
            method: "session/new",
            params: sessionOpenParams()
        )
        let response = requestResponse.result
        guard let sessionID = response["sessionId"] as? String else {
            throw ControllerError.protocolViolation("session/new response missing sessionId")
        }
        applyOpenedSessionConfiguration(
            from: response,
            sessionID: sessionID,
            inboundSequence: requestResponse.inboundSequence
        )
        diagnose(.phaseCompleted("session/new"))
        log("Completed ACP session/new sessionID=\(sessionID)")
        let identity = ACPProviderSessionIdentity(
            providerID: provider.providerID,
            runtimeSessionID: sessionID,
            loadSessionID: sessionID,
            loadSessionIDConfidence: .verified
        )
        providerSessionIdentity = identity
        return OpenSessionResult(
            sessionID: sessionID,
            providerSessionIdentity: identity,
            invalidatedResumeSessionID: nil
        )
    }

    func sessionOpenParams(existingSessionID: String? = nil) -> [String: Any] {
        var params: [String: Any] = [
            "cwd": sessionConfiguration.workingDirectory,
            "mcpServers": sessionConfiguration.mcpServers.map(\.acpJSONObject)
        ]
        if let existingSessionID {
            params["sessionId"] = existingSessionID
        }
        if !sessionConfiguration.metadata.isEmpty {
            params["_meta"] = sessionConfiguration.metadata.mapValues { $0.toAny() }
        }
        return params
    }

    struct PromptDispatch {
        let turnID: UUID
        let overlaps: Bool
        let receipt: PromptWriteReceipt?
        let replacementToken: SteeringReplacementToken?
    }

    func sendRequest(
        method: String,
        params: [String: Any],
        promptDispatch: PromptDispatch? = nil
    ) async throws -> [String: Any] {
        try await sendRequestResponse(method: method, params: params, promptDispatch: promptDispatch).result
    }

    func sendRequestResponse(
        method: String,
        params: [String: Any],
        promptDispatch: PromptDispatch? = nil
    ) async throws -> RequestResponse {
        guard process != nil else { throw ControllerError.processNotRunning }

        let requestID = JSONRPCID.int(nextRequestID)
        nextRequestID += 1

        return try await withCheckedThrowingContinuation { continuation in
            let timeoutTask = makeRequestTimeoutTaskIfNeeded(for: requestID, method: method)
            pendingRequests[requestID.storageKey] = PendingRequest(
                method: method,
                continuation: continuation,
                timeoutTask: timeoutTask
            )
            do {
                try sendJSONLine([
                    "jsonrpc": "2.0",
                    "id": requestID.jsonValue,
                    "method": method,
                    "params": params
                ], onWriteAttempt: { [self] in
                    if let promptDispatch {
                        try preparePromptWrite(promptDispatch, requestKey: requestID.storageKey)
                    }
                }, onFirstPositiveWrite: promptDispatch?.receipt.map { receipt in
                    { receipt.noteWriteAttempted() }
                })
                // Commit replacement suppression synchronously inside the actor right after
                // frame write, before awaiting the RPC response or firing receipt notifications.
                if let token = promptDispatch?.replacementToken,
                   heldSteeringReplacement?.token == token
                {
                    heldSteeringReplacement = nil
                }
                promptDispatch?.receipt?.noteWritten()
            } catch {
                let pendingRequest = pendingRequests.removeValue(forKey: requestID.storageKey)
                pendingRequest?.timeoutTask?.cancel()
                continuation.resume(throwing: error)
            }
        }
    }

    func preparePromptWrite(_ dispatch: PromptDispatch, requestKey: String) throws {
        // Encoding and diagnostics can suspend delivery long enough for Stop to win.
        // Check every prompt before claiming its write, including initial requests.
        try Task.checkCancellation()
        if let token = dispatch.replacementToken {
            guard heldSteeringReplacement?.token == token else {
                throw ControllerError.invalidState(expected: "active steering replacement token", actual: state)
            }
        }
        if let receipt = dispatch.receipt, !receipt.tryClaimWriteAdmission() {
            throw ControllerError.invalidState(expected: "unrevoked prompt write receipt", actual: state)
        }
        if steersWithoutCancellingPrompt {
            if dispatch.overlaps {
                guard let activePromptRequestKey, pendingRequests[activePromptRequestKey] != nil,
                      let activePromptTurnID,
                      state == .promptRunning, supersededPromptTurnID == nil
                else {
                    throw ControllerError.invalidState(expected: "pending Antigravity prompt", actual: state)
                }
                // Transfer stream ownership only once the pipe write is attempted.
                supersededPromptRequestKey = activePromptRequestKey
                supersededPromptTurnID = activePromptTurnID
                self.activePromptTurnID = dispatch.turnID
            } else if activePromptTurnID != dispatch.turnID {
                throw ControllerError.invalidState(expected: "current Antigravity prompt", actual: state)
            }
            activePromptRequestKey = requestKey
        }
    }

    func sendJSONLine(
        _ payload: [String: Any],
        onWriteAttempt: (() throws -> Void)? = nil,
        onFirstPositiveWrite: (() -> Void)? = nil
    ) throws {
        guard let stdinDescriptor = process?.stdinDescriptor else {
            throw ControllerError.processNotRunning
        }
        #if DEBUG
            captureRawACPEvent(kind: "jsonrpc.outbound", payload: payload)
        #endif
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        var frame = data
        frame.append(0x0A)
        if oracleRequestContext?.suppressSensitiveDiagnostics != true,
           let line = String(data: data, encoding: .utf8)
        {
            diagnose(.outboundJSON(line))
        }
        // Permission can change while an admitted prompt crosses to this actor.
        if payload["method"] as? String == "session/prompt", provider.providerID == .antigravity,
           antigravityPromptRequiresFullAccess, !antigravityFullAccessAuthority.withLock({ $0?() == true })
        {
            throw CancellationError()
        }
        try onWriteAttempt?()
        try FDWriteSupport.writeAll(frame, to: stdinDescriptor, onFirstPositiveWrite: onFirstPositiveWrite)
    }

    func failPendingRequests(with error: Error) {
        activePromptRequestKey = nil
        supersededPromptRequestKey = nil
        retiredPromptRequestKeys.removeAll()
        let permissions = pendingPermissionRequests.values
        pendingPermissionRequests.removeAll()
        permissionStorageKeyByApprovalID.removeAll()
        for permission in permissions {
            emit(.approvalCancelled(permission.request.requestID))
        }
        let pending = pendingRequests.values
        pendingRequests.removeAll()
        for pendingRequest in pending {
            pendingRequest.timeoutTask?.cancel()
            pendingRequest.continuation.resume(throwing: error)
        }
    }

    var pendingOpenCodePromptKey: String? {
        pendingRequests.first { $0.value.method == "session/prompt" }?.key
    }

    func updateOpenCodePromptLimit(from update: [String: Any]) {
        guard state == .promptRunning, let grace = openCodeLimitGrace,
              let key = pendingOpenCodePromptKey else { return }
        var retryDelay: Duration?
        switch update["sessionUpdate"] as? String {
        case "session_info_update":
            guard let meta = update["_meta"] as? [String: Any], let retry = meta["opencode/retry"] else { return }
            if let retry = retry as? [String: Any], let error = retry["error"] as? [String: Any] {
                if OpenCodeACPPromptLimit.matchesRetryError(error) {
                    // Keep a previously observed retry deadline if a later update is malformed.
                    guard let delay = OpenCodeACPPromptLimit.retryDelay(retry) else { return }
                    retryDelay = delay
                }
            } else if !(retry is NSNull) {
                return
            }
        case "agent_message_chunk", "agent_thought_chunk":
            guard let content = update["content"] as? [String: Any], let text = content["text"] as? String,
                  !text.isEmpty else { return }
        case "tool_call", "tool_call_update":
            guard let status = update["status"] as? String,
                  ["in_progress", "completed", "failed"].contains(status) else { return }
        default:
            return
        }
        // stderr and ACP stdout drain independently. A halt logged before this
        // update cannot re-arm the watchdog after the prompt resumed.
        lastOpenCodePromptProgress = Date()
        pendingRequests[key]?.timeoutTask?.cancel()
        pendingRequests[key]?.timeoutTask = nil
        if let retryDelay {
            armOpenCodePromptLimit(for: key, after: retryDelay + grace)
        }
    }

    func armOpenCodePromptLimit(for key: String, after delay: Duration) {
        pendingRequests[key]?.timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.expireOpenCodePromptLimit(for: key)
        }
    }

    func expireOpenCodePromptLimit(for key: String) {
        guard !Task.isCancelled, state == .promptRunning,
              let pending = pendingRequests.removeValue(forKey: key) else { return }
        retiredOpenCodePromptKey = key
        pending.continuation.resume(throwing: OpenCodeACPPromptLimit.rateLimitOrQuota)
    }

    func handleProtocolViolation(_ message: String) {
        guard state != .closing, state != .closed, processRetirementTask == nil else { return }
        emit(.stream(AIStreamResult(type: "error", text: message)))
        emitTerminal(state: .failed, errorText: message)
        state = .failed
        retireProcess(failure: .protocolViolation(message))
    }

    func requestTimeoutInterval(for method: String) -> TimeInterval? {
        switch method {
        case "initialize", "authenticate", "session/new", "session/load":
            requestTimeouts.bootstrapSeconds
        case "cursor/list_available_models", "session/set_config_option", "session/set_model":
            requestTimeouts.operationalSeconds
        default:
            nil
        }
    }

    func makeRequestTimeoutTaskIfNeeded(
        for requestID: JSONRPCID,
        method: String
    ) -> Task<Void, Never>? {
        guard let timeoutSeconds = requestTimeoutInterval(for: method), timeoutSeconds > 0 else {
            return nil
        }
        return Task { [weak self] in
            let duration = UInt64((timeoutSeconds * 1_000_000_000).rounded())
            do {
                try await Task.sleep(nanoseconds: duration)
            } catch {
                return
            }
            await self?.handleRequestTimeout(
                requestID: requestID,
                method: method,
                timeoutSeconds: timeoutSeconds
            )
        }
    }

    func handleRequestTimeout(
        requestID: JSONRPCID,
        method: String,
        timeoutSeconds: TimeInterval
    ) {
        for storageKey in candidateStorageKeys(for: requestID) {
            guard let pendingRequest = pendingRequests.removeValue(forKey: storageKey) else { continue }
            pendingRequest.timeoutTask?.cancel()
            let error = ControllerError.requestTimedOut(
                method: method,
                timeoutSeconds: timeoutSeconds,
                launchDescription: launchDescription,
                diagnosticHint: timeoutDiagnosticHint()
            )
            diagnose(.info(error.localizedDescription))
            pendingRequest.continuation.resume(throwing: error)
            return
        }
    }

    func timeoutDiagnosticHint() -> String {
        if invalidACPLineCount > 0 {
            let preview = lastInvalidACPLinePreview.map { " Last non-ACP stdout line: `\($0)`." } ?? ""
            return "The process wrote stdout, but at least one line was not newline-delimited ACP JSON.\(preview)"
        }
        if stdoutLineCount > 0 {
            let preview = lastStdoutPreview.map { " Last stdout line: `\($0)`." } ?? ""
            return "The process wrote stdout, but no matching ACP response arrived for this request.\(preview)"
        }
        if stdoutByteCount > 0 {
            return "The process wrote \(stdoutByteCount) stdout byte(s), but no newline-delimited ACP JSON response was parsed."
        }
        if stderrLineCount > 0 {
            let preview = lastStderrPreview.map { " Last stderr line: `\($0)`." } ?? ""
            return "The process did not write ACP stdout before timing out, but it wrote stderr.\(preview)"
        }
        return "The process stayed silent on ACP stdout/stderr. This usually means the selected command started an interactive/non-ACP mode instead of an ACP stdio server."
    }

    static func displayCommand(command: String, arguments: [String]) -> String {
        ([command] + arguments).map(displayShellToken).joined(separator: " ")
    }

    static func displayShellToken(_ token: String) -> String {
        guard !token.isEmpty else { return "''" }
        let safeScalars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-/=:"))
        if token.unicodeScalars.allSatisfy({ safeScalars.contains($0) }) {
            return token
        }
        return "'\(token.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    static func truncatedDiagnosticPreview(_ text: String, limit: Int = 240) -> String {
        guard text.count > limit else { return text }
        let end = text.index(text.startIndex, offsetBy: limit)
        return String(text[..<end]) + "…"
    }
}
