import Foundation
import MCP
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
    func scheduleCodexIdleShutdownIfNeeded(
        for session: AgentTabSession,
        reason: String,
        effectiveRunState: AgentSessionRunState? = nil
    ) {
        let runState = effectiveRunState ?? session.runState
        guard session.selectedAgent == .codexExec,
              session.codexController != nil,
              !session.isCodexComputerUseArmed,
              session.pendingApproval == nil,
              !runState.isActive
        else {
            cancelCodexIdleShutdown(for: session.tabID)
            return
        }
        cancelCodexIdleShutdown(for: session.tabID)
        let tabID = session.tabID
        let delayNanos = codexIdleShutdownDelayNanos
        logCodex("[AgentModeVM][CodexIdle] scheduled shutdown in 300s for tab \(tabID) reason=\(reason)")
        codexIdleShutdownTasksByTabID.set(
            tabID,
            task: Task { [weak self, weak session] in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: delayNanos)
                defer { self.codexIdleShutdownTasksByTabID.remove(tabID) }
                guard !Task.isCancelled else { return }
                guard let session else { return }
                guard session.selectedAgent == .codexExec,
                      session.codexController != nil,
                      !session.isCodexComputerUseArmed,
                      session.pendingApproval == nil,
                      !session.runState.isActive
                else {
                    return
                }
                if session.codexConversationID != nil || session.codexRolloutPath != nil {
                    markCodexReconnectNeeded(for: session, source: "idle-timeout", scheduleSave: false)
                }
                logCodex("[AgentModeVM][CodexIdle] shutting down idle app-server for tab \(tabID) reason=\(reason)")
                await shutdownCodexSession(session, reclaimOnlyIfStillIdle: true)
                presentationRuntime.requestUIRefresh(for: session, urgent: true)
                persistenceRuntime?.scheduleSave(for: session)
            }
        )
    }

    func cancelCodexIdleShutdown(for tabID: UUID) {
        codexIdleShutdownTasksByTabID.cancel(tabID)
    }

    func stopAllCodexIdleShutdownTasks() {
        codexIdleShutdownTasksByTabID.cancelAll()
    }

    func updateCodexStallWatchdogState(for session: AgentTabSession) {
        guard codexStallWatchdogProbeThreshold > 0, codexStallWatchdogRecoveryThreshold > 0 else {
            stopCodexStallWatchdog(for: session.tabID)
            return
        }
        guard session.selectedAgent == .codexExec,
              session.codexController != nil,
              session.runState.isActive,
              !hasPendingCodexInteraction(for: session)
        else {
            stopCodexStallWatchdog(for: session.tabID)
            return
        }
        ensureCodexStallWatchdog(for: session)
    }

    func runInteractionStateChanged(
        for session: AgentTabSession,
        reason: AgentRunInteractionStateChangeReason
    ) {
        handleRunInteractionStateChange(for: session, reason: reason)
    }

    func handleRunInteractionStateChange(
        for session: AgentTabSession,
        reason: AgentRunInteractionStateChangeReason
    ) {
        _ = reason
        updateCodexStallWatchdogState(for: session)
    }

    private func ensureCodexStallWatchdog(for session: AgentTabSession) {
        guard !codexStallWatchdogTasksByTabID.hasTask(for: session.tabID) else { return }
        let tabID = session.tabID
        codexStallWatchdogTasksByTabID.set(
            tabID,
            task: Task { [weak self, weak session] in
                var removedTaskEntry = false
                defer {
                    if let self, !removedTaskEntry {
                        self.codexStallWatchdogTasksByTabID.remove(tabID)
                    }
                }
                while !Task.isCancelled {
                    guard let self else { return }
                    try? await Task.sleep(nanoseconds: codexStallWatchdogPollIntervalNanos)
                    guard !Task.isCancelled else { return }
                    guard let session else { return }
                    guard session.selectedAgent == .codexExec,
                          session.codexController != nil,
                          session.runState.isActive,
                          !hasPendingCodexInteraction(for: session)
                    else {
                        codexStallWatchdogTasksByTabID.remove(tabID)
                        removedTaskEntry = true
                        return
                    }
                    let now = Date()
                    if shouldSuppressCodexWatchdog(for: session, now: now) {
                        continue
                    }
                    let referenceDate = codexWatchdogReferenceDate(for: session)
                    guard now.timeIntervalSince(referenceDate) >= codexStallWatchdogProbeThreshold else {
                        continue
                    }
                    let hardToolReasons = hardLocalToolLivenessReasons(for: session)
                    if !hardToolReasons.isEmpty {
                        recordCodexWatchdogProgress(for: session, at: now)
                        logCodex("[AgentModeVM][CodexWatchdog] suppressing watchdog for tab \(tabID) because strong local tool liveness is still active reasons=\(hardToolReasons.joined(separator: ","))")
                        continue
                    }
                    logCodex("[AgentModeVM][CodexWatchdog] probe threshold reached for tab \(tabID); evaluating recovery")
                    let watchdogRunID = session.runID
                    guard let watchdogRunAttemptID = session.activeRunAttemptID else {
                        codexStallWatchdogTasksByTabID.remove(tabID)
                        removedTaskEntry = true
                        return
                    }
                    switch await attemptCodexRecovery(
                        session: session,
                        trigger: .stallWatchdog,
                        sourceController: session.codexController,
                        expectedRunAttemptID: watchdogRunAttemptID
                    ) {
                    case .recovered, .skipped:
                        codexStallWatchdogTasksByTabID.remove(tabID)
                        removedTaskEntry = true
                        updateCodexStallWatchdogState(for: session)
                        return
                    case let .unrecoverable(errorMessage):
                        guard shouldFinalizeAfterRecovery(
                            session: session,
                            expectedRunID: watchdogRunID,
                            expectedRunAttemptID: watchdogRunAttemptID,
                            source: "stall-watchdog"
                        ) else {
                            codexStallWatchdogTasksByTabID.remove(tabID)
                            removedTaskEntry = true
                            updateCodexStallWatchdogState(for: session)
                            return
                        }
                        await finalizeCodexRun(
                            session,
                            turnStatus: .failed,
                            reason: "stall-watchdog",
                            errorMessage: errorMessage,
                            notifyOnCompleted: false,
                            deleteDeferredFilesWhenFailureHasNoInFlight: true
                        )
                        codexStallWatchdogTasksByTabID.remove(tabID)
                        removedTaskEntry = true
                        return
                    }
                }
            }
        )
    }

    func stopCodexStallWatchdog(for tabID: UUID) {
        codexStallWatchdogTasksByTabID.cancel(tabID)
    }

    func stopAllCodexStallWatchdogTasks() {
        codexStallWatchdogTasksByTabID.cancelAll()
    }

    private static func runningBashProcessScan(in items: [AgentChatItem]) -> RunningBashProcessScan {
        var entries: [RunningBashProcessScanEntry] = []
        var processIDs: Set<String> = []
        for index in items.indices {
            let item = items[index]
            guard item.kind == .toolResult else { continue }
            guard normalizedExternalToolName(item.toolName) == "bash" else { continue }
            let parsed = BashToolResultParser.parseLivenessMetadata(raw: item.toolResultJSON)
            guard parsed.isRunning else { continue }
            guard let processID = parsed.processID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !processID.isEmpty
            else {
                continue
            }
            entries.append(.init(index: index, processID: processID))
            processIDs.insert(processID)
        }
        return RunningBashProcessScan(entries: entries, processIDs: processIDs)
    }

    #if DEBUG
        func codexEventMetricKind(_ event: CodexNativeSessionController.Event) -> String {
            switch event {
            case .assistantDelta: "assistantDelta"
            case .canonicalAssistantDelta: "canonicalAssistantDelta"
            case .assistantCompleted: "assistantCompleted"
            case .reasoningDelta: "reasoningDelta"
            case .reasoningCompleted: "reasoningCompleted"
            case .responseUsage: "responseUsage"
            case .tokenUsage: "tokenUsage"
            case .approvalRequest: "approvalRequest"
            case .permissionsRequest: "permissionsRequest"
            case .requestUserInput: "requestUserInput"
            case .mcpElicitationRequest: "mcpElicitationRequest"
            case .serverRequestIssue: "serverRequestIssue"
            case .toolCall: "toolCall"
            case .toolResult: "toolResult"
            case .commandExecutionRunning: "commandExecutionRunning"
            case .turnStarted: "turnStarted"
            case .turnCompleted: "turnCompleted"
            case .contextCompacted: "contextCompacted"
            case .livenessActivity: "livenessActivity"
            case .errorNotification: "errorNotification"
            case .error: "error"
            case .system: "system"
            }
        }
    #endif

    func debugCodexEventSummary(_ event: CodexNativeSessionController.Event) -> String {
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
        case .responseUsage:
            "responseUsage"
        case let .tokenUsage(usage):
            "tokenUsage modelContextWindow=\(usage.modelContextWindow.map(String.init(describing:)) ?? "nil") lastTotalTokens=\(usage.lastTotalTokens.map(String.init(describing:)) ?? "nil") totalTotalTokens=\(usage.totalTotalTokens.map(String.init(describing:)) ?? "nil")"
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
        case let .toolCall(name, invocationID, _, _):
            "toolCall tool=\(name) invocationID=\(invocationID?.uuidString ?? "nil")"
        case let .toolResult(name, invocationID, _, resultJSON, isError, _):
            "toolResult tool=\(name) invocationID=\(invocationID?.uuidString ?? "nil") isError=\(isError.map(String.init(describing:)) ?? "nil") resultChars=\(resultJSON.count)"
        case let .commandExecutionRunning(update):
            "commandExecutionRunning invocationID=\(update.invocationID?.uuidString ?? "nil") processID=\(update.processID ?? "nil") outputChars=\(update.appendedOutput?.count ?? 0)"
        case let .turnStarted(turnID):
            "turnStarted turnID=\(turnID ?? "nil")"
        case let .turnCompleted(turnID, status, failure):
            "turnCompleted turnID=\(turnID ?? "nil") status=\(status) failure=\(failure != nil)"
        case let .contextCompacted(turnID):
            "contextCompacted turnID=\(turnID ?? "nil")"
        case let .livenessActivity(activity):
            "livenessActivity kind=\(activity.kind.rawValue) method=\(activity.method) activeFlags=\(activity.activeFlags.joined(separator: ","))"
        case let .errorNotification(notification):
            "errorNotification willRetry=\(notification.willRetry.map(String.init(describing:)) ?? "nil") message=\(notification.message)"
        case let .error(message):
            "error chars=\(message.count)"
        case let .system(message):
            "system chars=\(message.count)"
        }
    }

    func reconcileCodexCommandExecutionRunningUpdate(
        toolName: String,
        argsJSON: String?,
        resultJSON: String?,
        isError: Bool?,
        session: AgentTabSession
    ) {
        let observedAt = Date()
        if Self.normalizedExternalToolName(toolName) == "write_stdin",
           let runningUpdate = CodexNativeSessionController.commandExecutionRunningUpdate(
               fromToolName: toolName,
               argsJSON: argsJSON,
               resultJSON: resultJSON,
               isError: isError
           )
        {
            let applyResult = applyLiveBashRunningUpdate(runningUpdate, session: session, observedAt: observedAt)
            guard applyResult.didChange else { return }
            switch applyResult {
            case .noChange:
                break
            case .liveStateOnly:
                presentationRuntime.requestUIRefresh(for: session, scope: .transcriptRuntime)
            case .materializedTranscript:
                presentationRuntime.requestUIRefresh(for: session)
            }
            return
        }
        guard Self.normalizedExternalToolName(toolName) == "bash" else { return }
        let metadata = BashToolResultParser.parseLivenessMetadata(raw: resultJSON)
        let parsedResult = Self.parsedBashLivenessResult(metadata: metadata, argsJSON: argsJSON)
        if parsedResult.isRunning {
            if let terminalApplyResult = applyLateRunningOutputToTerminalBashResultIfNeeded(
                toolName: toolName,
                invocationID: nil,
                argsJSON: argsJSON,
                processID: parsedResult.processID,
                appendedOutput: parsedResult.output,
                session: session
            ) {
                guard terminalApplyResult.didChange else { return }
                presentationRuntime.requestUIRefresh(for: session)
                persistenceRuntime?.scheduleSave(for: session)
                return
            }
            if upsertLiveBashExecution(
                toolName: toolName,
                invocationID: nil,
                argsJSON: argsJSON,
                parsedResult: parsedResult,
                metadata: metadata,
                session: session,
                observedAt: observedAt
            ) {
                let shouldMaterializeRunningOutput = canMaterializeRunningBashOutput(for: session)
                if shouldMaterializeRunningOutput,
                   let state = existingBashExecutionLookup(
                       invocationID: nil,
                       processID: parsedResult.processID,
                       fallbackSignature: Self.canonicalNativeToolFallbackSignature(toolName: toolName, argsJSON: argsJSON),
                       session: session
                   )?.state
                {
                    _ = materializeRunningBashExecution(state, session: session)
                }
                presentationRuntime.requestUIRefresh(
                    for: session,
                    scope: shouldMaterializeRunningOutput ? .full : .transcriptRuntime
                )
            }
            return
        }
        if finalizeLiveBashExecution(
            toolName: toolName,
            invocationID: nil,
            argsJSON: argsJSON,
            resultJSON: resultJSON,
            statusWord: parsedResult.statusWord ?? (isError == true ? "failed" : "completed"),
            isError: isError,
            session: session,
            observedAt: observedAt
        ) {
            presentationRuntime.requestUIRefresh(for: session)
            persistenceRuntime?.scheduleSave(for: session)
        }
    }

    @discardableResult
    private func applyCodexCommandExecutionRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession
    ) -> Bool {
        applyLiveBashRunningUpdate(runningUpdate, session: session, observedAt: Date()).didChange
    }

    @discardableResult
    private func applyCodexCommandExecutionRunningUpdate(
        _ runningUpdate: CodexNativeSessionController.CommandExecutionRunningUpdate,
        session: AgentTabSession,
        runningItemIndex: inout CodexNativeSessionController.CommandExecutionRunningItemIndex?
    ) -> Bool {
        runningItemIndex = nil
        return applyLiveBashRunningUpdate(runningUpdate, session: session, observedAt: Date()).didChange
    }

    func reconcilePersistedCodexCommandStatusIfNeeded(
        session: AgentTabSession,
        force: Bool = false
    ) {
        guard !session.subscriptionAccountBinding.blocksProviderOperations else { return }
        if !force {
            guard !session.hasReconciledPersistedCodexCommandStatus else { return }
        }
        session.hasReconciledPersistedCodexCommandStatus = true
        guard session.selectedAgent == .codexExec else { return }
        guard let rolloutPath = session.codexRolloutPath else {
            rebuildLiveBashExecutionState(from: session)
            return
        }
        var reconciledItems = session.items
        let didReconcile = CodexNativeSessionController.reconcilePersistedCommandExecutionStatuses(
            in: &reconciledItems,
            rolloutPath: rolloutPath
        )
        if didReconcile {
            session.setItemsSilently(reconciledItems, reason: .codexCommandStatusReconciliation)
        }
        rebuildLiveBashExecutionState(from: session)
        guard didReconcile else { return }
        session.isDirty = true
        presentationRuntime.requestUIRefresh(for: session)
        persistenceRuntime?.scheduleSave(for: session)
    }

    func finalizePendingToolCalls(
        in session: AgentTabSession,
        turnStatus: CodexNativeSessionController.TurnStatus
    ) {
        var didUpdate = false
        let fallbackResultJSON = Self.fallbackToolResultJSON(for: turnStatus)
        let terminalState = Self.agentSessionRunState(for: turnStatus)
        for index in session.items.indices {
            guard session.items[index].kind == .toolCall else { continue }
            var updated = session.items[index]
            let isAgentControlTool = AgentTranscriptIO.isAgentControlToolName(updated.toolName)
            let isRepoPromptTool = MCPIntegrationHelper.isRepoPromptToolNameAfterNormalization(updated.toolName)
            if isRepoPromptTool, !isAgentControlTool {
                continue
            }
            let agentControlFallback = isAgentControlTool
                ? AgentTranscriptIO.terminalFallbackToolResult(for: terminalState, item: updated)
                : nil
            updated.kind = .toolResult
            let existingResult = updated.toolResultJSON?.trimmingCharacters(in: .whitespacesAndNewlines)
            if existingResult?.isEmpty != false {
                let resultJSON = agentControlFallback?.json ?? fallbackResultJSON
                updated.toolResultJSON = resultJSON
                updated.text = resultJSON
            } else {
                updated.text = updated.toolResultJSON ?? fallbackResultJSON
            }
            if let agentControlFallback {
                updated.toolIsError = agentControlFallback.isError
            } else if turnStatus == .failed, updated.toolIsError == nil {
                updated.toolIsError = true
            }
            session.replaceItem(at: index, with: updated)
            didUpdate = true
        }
        if didUpdate {
            session.isDirty = true
        }
    }

    private static func agentSessionRunState(for turnStatus: CodexNativeSessionController.TurnStatus) -> AgentSessionRunState {
        switch turnStatus {
        case .completed:
            .completed
        case .interrupted:
            .cancelled
        case .failed:
            .failed
        }
    }

    func finalizeLingeringRunningCommandExecutionResults(
        in session: AgentTabSession,
        turnStatus: CodexNativeSessionController.TurnStatus
    ) {
        let terminalStatus = Self.terminalCommandStatusWord(for: turnStatus)
        let shouldError = (turnStatus == .failed)
        for execution in Array(session.bashLiveExecutionByKey.values) where execution.isRunning {
            _ = finalizeLiveBashExecution(
                toolName: execution.toolName,
                invocationID: execution.invocationID,
                argsJSON: session.items.first(where: { $0.id == execution.transcriptItemID })?.toolArgsJSON,
                resultJSON: nil,
                statusWord: terminalStatus,
                isError: shouldError,
                session: session,
                observedAt: Date()
            )
        }

        for index in session.items.indices {
            let item = session.items[index]
            guard item.kind == .toolResult,
                  Self.resultPayloadIsRunningCommandExecution(item.toolResultJSON)
            else {
                continue
            }
            var updated = item
            let resultJSON = Self.withCommandExecutionTerminalStatus(
                raw: item.toolResultJSON,
                status: terminalStatus
            )
            updated.toolResultJSON = resultJSON
            updated.toolIsError = shouldError
            updated.text = resultJSON
            session.replaceItem(at: index, with: updated)
        }
    }

    private static func fallbackToolResultJSON(for turnStatus: CodexNativeSessionController.TurnStatus) -> String {
        let status: String = (turnStatus == .failed) ? "failed" : "unknown"
        let payload: [String: Any] = [
            "status": status,
            "note": "No tool result payload was received before the turn ended."
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        return "{\"status\":\"\(status)\"}"
    }

    private static func terminalCommandStatusWord(for turnStatus: CodexNativeSessionController.TurnStatus) -> String {
        switch turnStatus {
        case .completed:
            "completed"
        case .interrupted:
            "cancelled"
        case .failed:
            "failed"
        }
    }

    private static func resultPayloadIsRunningCommandExecution(_ raw: String?) -> Bool {
        guard let raw,
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else {
            return false
        }
        let normalizedType = type
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
        guard normalizedType == "commandexecution" else { return false }
        return BashToolResultParser.parseLivenessMetadata(raw: raw).isRunning
    }

    static func withCommandExecutionTerminalStatus(raw: String?, status: String) -> String {
        let trimmedRaw = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var object: [String: Any] = [:]
        if let raw,
           let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            object = json
        } else if !trimmedRaw.isEmpty {
            object["aggregatedOutput"] = trimmedRaw
        }

        if (object["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            object["type"] = "commandExecution"
        }
        object["status"] = status

        if object["processId"] == nil, let processID = object["process_id"] {
            object["processId"] = processID
        }
        object.removeValue(forKey: "process_id")

        let hasExitCode =
            object["exitCode"] != nil
                || object["exit_code"] != nil
                || object["code"] != nil
        if !hasExitCode {
            switch status {
            case "completed":
                object["exitCode"] = 0
            case "failed", "cancelled", "canceled":
                object["exitCode"] = 1
            default:
                break
            }
        }

        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let json = String(data: data, encoding: .utf8)
        else {
            return #"{"type":"commandExecution","status":"\#(status)"}"#
        }
        return json
    }

    static func computerUseAllowsDecision(_ decision: AgentApprovalDecision, session: AgentTabSession) -> Bool {
        guard session.codexControllerFeatureState?.computerUseEnabled == true else { return true }
        switch decision {
        case .acceptForSession, .acceptWithExecpolicyAmendment: return false
        case .accept, .decline, .cancel: return true
        }
    }

    static func allowsApprovalDecision(_ decision: AgentApprovalDecision, request: AgentApprovalRequest, session: AgentTabSession) -> Bool {
        guard request.allows(decision) else { return false }
        guard case .codex = request.requestID else { return true }
        return computerUseAllowsDecision(decision, session: session)
    }

    // MARK: - MCP Tool Auto-Approval

    /// Returns true when all questions in a `requestUserInput` event are MCP tool-call approval
    /// prompts. RepoPrompt hosts the MCP server, so it can unconditionally trust its own tools.
    static func shouldAutoApproveCodexMCPToolRequest(_ request: AgentRequestUserInputRequest) -> Bool {
        guard !request.questions.isEmpty else { return false }
        return request.questions.allSatisfy { $0.id.hasPrefix("mcp_tool_call_approval") }
    }

    /// Builds an auto-approval response that answers each MCP approval question with a
    /// session-scoped option when available, falling back to the first option label.
    static func buildAutoApprovalResponse(for request: AgentRequestUserInputRequest) -> AgentRequestUserInputResponse {
        var answers: [String: [String]] = [:]
        for question in request.questions where question.id.hasPrefix("mcp_tool_call_approval") {
            let label = question.options.first(where: { $0.label == "Allow for this session" })?.label
                ?? question.options.first?.label
                ?? "Allow"
            answers[question.id] = [label]
        }
        return AgentRequestUserInputResponse(answersByQuestionID: answers)
    }

    static func buildPermissionsResult(decision: AgentApprovalDecision, request: AgentPermissionsRequest) -> [String: Any] {
        let permissions: [String: Any]
        let scope: String
        switch decision {
        case .accept:
            permissions = request.permissionsObject
            scope = "turn"
        case .acceptForSession:
            permissions = request.permissionsObject
            scope = "session"
        case .decline, .cancel, .acceptWithExecpolicyAmendment:
            permissions = [:]
            scope = "turn"
        }
        return [
            "permissions": permissions,
            "scope": scope,
            "strictAutoReview": false
        ]
    }

    static func buildApprovalResult(decision: AgentApprovalDecision, request: AgentApprovalRequest) -> [String: Any]? {
        guard request.allows(decision) else { return nil }
        // The server request id already scopes routing. Keep payload to `{ decision }`.
        let decisionValue: String
        switch decision {
        case .accept:
            decisionValue = "accept"
        case .decline:
            decisionValue = "decline"
        case .cancel:
            decisionValue = "cancel"
        case .acceptForSession:
            decisionValue = "acceptForSession"
        case let .acceptWithExecpolicyAmendment(amendment):
            guard let parsed = AgentApprovalDecision.parseExecpolicyAmendment(amendment) else { return nil }
            return [
                "decision": [
                    "acceptWithExecpolicyAmendment": [
                        "execpolicy_amendment": parsed
                    ]
                ]
            ]
        }
        return ["decision": decisionValue]
    }

    func clearCodexSessionState(_ session: AgentTabSession) {
        let includesComputerUse = session.codexControllerFeatureState?.computerUseEnabled == true
        cancelCodexThreadNameSync(for: session.tabID)
        cancelCodexTabScopedControllerTasks(for: session.tabID)
        clearCodexRecoveryAttempt(for: session.runID)
        resetCodexResumeTimeoutState(for: session)
        session.codexOversizedResumeTarget = nil
        session.clearCodexConversationIdentity()
        session.codexRolloutPath = nil
        session.providerCleanupHandle = nil
        session.codexContextUsage = nil
        usageRuntime.clearContextUsageSnapshot(for: session)
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.codexReasoningSegmentsByKey.removeAll()
        session.pendingCodexAssistantScope = nil
        session.codexAssistantRowIDByScope.removeAll()
        session.runningStatusSource = nil
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningByKey.removeAll()
        session.attachmentTurnState = .idle
        clearPendingAssistantDelta(session)
        session.codexModel = nil
        session.codexReasoningEffort = nil
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled because the session was cleared.",
            mode: .discardInput
        )
        resetTrackedCodexTurns(session)
        session.codexNeedsReconnect = false
        session.codexComputerUseArmingRequestID = nil
        session.pendingCodexComputerUseActivation = nil
        clearCodexPendingInteractions(in: session)
        if let controller = session.codexController {
            retireCodexController(
                controller,
                tabID: session.tabID,
                source: "clear-session-state",
                includesComputerUse: includesComputerUse
            )
        }
        clearCodexControllerRuntimeState(for: session)
        clearCodexNativeToolLiveness(session)
        stopCodexToolTracking(for: session)
    }

    func drainCodexTerminalBuffersForCancellation(_ session: AgentTabSession) {
        guard session.selectedAgent == .codexExec else { return }
        drainCodexTerminalOutput(session, turnStatus: .interrupted)
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled with the active run."
        )
        resetTrackedCodexTurns(session)
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.codexReasoningSegmentsByKey.removeAll()
        session.pendingCodexAssistantScope = nil
        session.codexAssistantRowIDByScope.removeAll()
    }

    func codexTerminalBuffersAreDrained(_ session: AgentTabSession) -> Bool {
        session.pendingCommandRunningByKey.isEmpty
            && session.pendingCommandRunningFlushTask == nil
            && session.pendingAssistantDelta.isEmpty
            && session.assistantDeltaFlushTask == nil
    }

    struct CodexCancellationTarget {
        let controller: any CodexSessionControlling
        let authoritativeTurnIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity?
    }

    func captureCodexCancellationTarget(
        _ session: AgentTabSession,
        expectedRunID: UUID?
    ) -> CodexCancellationTarget? {
        guard session.selectedAgent == .codexExec,
              let controller = session.codexController
        else { return nil }
        let authoritativeTurnIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity? = if let identity = session.codexAuthoritativeActiveTurn,
                                                                                            identity.runID == expectedRunID,
                                                                                            authoritativeCodexTurnIsCurrent(identity, session: session),
                                                                                            identity.controllerInstanceID == ObjectIdentifier(controller)
        {
            identity
        } else {
            nil
        }
        return .init(
            controller: controller,
            authoritativeTurnIdentity: authoritativeTurnIdentity
        )
    }

    func prepareCodexCancellationTeardown(
        _ session: AgentTabSession,
        expectedRunID: UUID?,
        capturedTarget: CodexCancellationTarget?
    ) -> (@MainActor () async -> Void)? {
        guard session.selectedAgent == .codexExec else { return nil }
        let controller = capturedTarget?.controller ?? session.codexController
        let includesComputerUse = session.codexControllerFeatureState?.computerUseEnabled == true
        let authoritativeTurnIdentity = capturedTarget?.authoritativeTurnIdentity
        if session.codexConversationID != nil || session.codexRolloutPath != nil {
            markCodexReconnectNeeded(for: session, source: "user-cancel-detached", scheduleSave: false)
        }
        cancelCodexThreadNameSync(for: session.tabID)
        cancelCodexTabScopedControllerTasks(for: session.tabID)
        clearCodexControllerRuntimeState(for: session)
        // Force reset: user cancel is decided synchronously (expectedRunID was
        // captured by the caller in the same main-actor region).
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        clearCodexNativeToolLiveness(session)
        let retirement: CodexControllerRetirementReceipt? = if let controller {
            retireCodexController(
                controller,
                tabID: session.tabID,
                source: "user-cancel",
                includesComputerUse: includesComputerUse,
                beforeShutdown: {
                    if let authoritativeTurnIdentity {
                        do {
                            _ = try await controller.interruptUserTurn(
                                expectedTurnID: authoritativeTurnIdentity.turnID
                            )
                        } catch {
                            AgentModeViewModel.logCodexDebug(
                                "[AgentModeVM][CodexCancel] interrupt reconciliation failed: \(error.localizedDescription)"
                            )
                        }
                    } else {
                        do {
                            _ = try await controller.reconcileAndInterruptCurrentTurn()
                        } catch {
                            AgentModeViewModel.logCodexDebug(
                                "[AgentModeVM][CodexCancel] active-turn reconciliation failed: \(error.localizedDescription)"
                            )
                        }
                    }
                }
            )
        } else {
            nil
        }
        // An already-detached controller may still be retiring. Preserve that
        // existing join, but never discover a successor's tab task after suspension.
        let detachedRetirement = controller == nil ? codexControllerRetirementTaskByTabID[session.tabID]?.task : nil
        // Capture the observer owner in the same synchronous detach as the provider. A successor
        // can reuse this tab and run ID while shutdown is suspended; it owns a different tracker.
        let tracking = toolTrackingByTabID[session.tabID]
        let detachedTracking = tracking?.trackedRunID == expectedRunID ? tracking : nil
        if detachedTracking != nil { toolTrackingByTabID.removeValue(forKey: session.tabID) }
        return {
            await retirement?.waitForCompletion()
            await detachedRetirement?.value
            await detachedTracking?.stopTracking()
        }
    }

    func cancelCodexRun(_ session: AgentTabSession) async {
        guard session.selectedAgent == .codexExec else { return }
        let expectedRunID = session.runID
        let capturedTarget = captureCodexCancellationTarget(
            session,
            expectedRunID: expectedRunID
        )
        drainCodexTerminalBuffersForCancellation(session)
        let teardown = prepareCodexCancellationTeardown(
            session,
            expectedRunID: expectedRunID,
            capturedTarget: capturedTarget
        )
        await teardown?()
    }

    /// Tab/context-terminal shutdown with force semantics (unless
    /// `preserveNonCodexRunState` / `reclaimOnlyIfStillIdle` narrow it): any run
    /// identity present after the awaits must not survive. Workspace-switch
    /// discard does not use this path; it transfers ownership synchronously via
    /// `detachForWorkspaceSwitchFinalizeSync` and retires the handle in the
    /// background.
    func shutdownCodexSession(
        _ session: AgentTabSession,
        preserveNonCodexRunState: Bool = false,
        reclaimOnlyIfStillIdle: Bool = false
    ) async {
        cancelCodexThreadNameSync(for: session.tabID)
        cancelCodexTabScopedControllerTasks(for: session.tabID)
        clearCodexRecoveryAttempt(for: session.runID)
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningByKey.removeAll()
        if !preserveNonCodexRunState {
            session.attachmentTurnState = .idle
        }
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled because the session shut down."
        )
        resetTrackedCodexTurns(session)
        session.codexComputerUseArmingRequestID = nil
        session.pendingCodexComputerUseActivation = nil
        let controllerToRetire = session.codexController
        let includesComputerUse = session.codexControllerFeatureState?.computerUseEnabled == true
        clearCodexControllerRuntimeState(for: session)
        if let controllerToRetire {
            retireCodexController(
                controllerToRetire,
                tabID: session.tabID,
                source: "session-shutdown",
                includesComputerUse: includesComputerUse
            )
        }
        await awaitCodexControllerRetirement(for: session.tabID)
        if reclaimOnlyIfStillIdle {
            // Idle reclaim races live submission: a follow-up that started while
            // the retirement drained owns the tab now, and it may have reused
            // the prior run ID, so run-ID staleness cannot detect it. Skip the
            // entire remaining tab-scoped tail unless the session is still idle.
            guard session.activeRunOwnership == nil,
                  !session.runState.isActive,
                  session.codexController == nil
            else {
                logCodex("[AgentModeVM][CodexIdle] skipping idle reclaim tail for tab \(session.tabID); session is no longer idle")
                return
            }
        }
        if !preserveNonCodexRunState {
            // Force semantics: tab/context-terminal callers require that no
            // run identity survives, including a successor's.
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
        }
        await stopCodexToolTrackingAndWait(for: session)
    }

    /// Ownership handle for a Codex runtime detached from a discarded session by
    /// the synchronous workspace-switch finalize phase. Instance-scoped: retiring
    /// it never consults live session state or tab-keyed registries.
    struct DetachedCodexController {
        fileprivate let controller: (any CodexSessionControlling)?
        fileprivate let toolTracking: AgentToolTrackingController?
    }

    /// Synchronous half of workspace-switch discard: clears the discarded
    /// session's Codex run/turn bookkeeping and transfers the controller and
    /// tool-tracking instances into a detached handle. Runs on the main actor
    /// with no suspension, after all cancellation awaits and before the session
    /// map is cleared, so every mutation here is provably pre-successor.
    /// `runIDs` identify recovery bookkeeping to clear synchronously. Observer cleanup belongs
    /// only to the detached tracking controller's registration token.
    func detachForWorkspaceSwitchFinalizeSync(
        _ session: AgentTabSession,
        runIDs: [UUID],
        preserveNonCodexRunState: Bool = false
    ) -> DetachedCodexController? {
        cancelCodexThreadNameSync(for: session.tabID)
        cancelCodexTabScopedControllerTasks(for: session.tabID)
        for runID in runIDs {
            clearCodexRecoveryAttempt(for: runID)
        }
        session.pendingCommandRunningFlushTask?.cancel()
        session.pendingCommandRunningFlushTask = nil
        session.pendingCommandRunningByKey.removeAll()
        if !preserveNonCodexRunState { session.attachmentTurnState = .idle }
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-up was cancelled because the session shut down."
        )
        resetTrackedCodexTurns(session)
        session.codexComputerUseArmingRequestID = nil
        session.pendingCodexComputerUseActivation = nil
        let controller = session.codexController
        if session.codexControllerFeatureState?.computerUseEnabled == true { controller?.revokeComputerUseAutoApproval() }
        clearCodexControllerRuntimeState(for: session)
        let toolTracking = toolTrackingByTabID.removeValue(forKey: session.tabID)
        guard controller != nil || toolTracking != nil else {
            return nil
        }
        return DetachedCodexController(
            controller: controller,
            toolTracking: toolTracking
        )
    }

    /// Background half of workspace-switch discard: retires a handle captured by
    /// `detachForWorkspaceSwitchFinalizeSync`. Deliberately registry-free — the
    /// controller instance is unreachable from any live session, so it is shut
    /// down directly instead of through the tab-keyed retirement queue a
    /// same-tab successor may be using. Bypassing the retirement claims cannot
    /// double-shutdown a controller: every claiming path (`shutdownCodexSession`,
    /// `invalidateCodexControllerForReconnect`, provider switch) synchronously
    /// nils the session's `codexController` in the same main-actor region that
    /// registers the claim, before any await — so the finalize detach, which
    /// only captures `session.codexController`, can never observe an
    /// already-claimed instance.
    func retireDetachedControllerForWorkspaceSwitch(
        _ detached: DetachedCodexController
    ) async {
        if let controller = detached.controller {
            await controller.shutdown()
        }
        if let toolTracking = detached.toolTracking {
            await toolTracking.stopTracking()
        }
        // stopTracking joins the original registration and its exact observer-token teardown.
        // The discarded run IDs are not authority over observers installed by a successor.
    }
}

#if DEBUG
    extension CodexAgentModeCoordinator {
        @MainActor
        func testSimulateRepoPromptToolCall(
            invocationID: UUID?,
            toolName: String,
            args: [String: Value]?,
            session: AgentTabSession
        ) {
            handleCodexToolCall(invocationID: invocationID, toolName: toolName, args: args, session: session)
        }

        @MainActor
        func testSimulateRepoPromptToolResult(
            invocationID: UUID?,
            toolName: String,
            args: [String: Value]?,
            resultJSON: String,
            isError: Bool,
            session: AgentTabSession
        ) {
            handleCodexToolResult(
                invocationID: invocationID,
                toolName: toolName,
                args: args,
                resultJSON: resultJSON,
                isError: isError,
                session: session
            )
        }

        @MainActor
        func testFinalizePendingToolCalls(
            in session: AgentTabSession,
            turnStatus: CodexNativeSessionController.TurnStatus
        ) {
            finalizePendingToolCalls(in: session, turnStatus: turnStatus)
        }

        @MainActor
        func testSimulateBashRunningUpdate(
            invocationID: UUID?,
            processID: String,
            appendedOutput: String,
            sealsAssistantBoundary: Bool,
            session: AgentTabSession
        ) async {
            let update = CodexNativeSessionController.CommandExecutionRunningUpdate(
                invocationID: invocationID,
                processID: processID,
                appendedOutput: appendedOutput.isEmpty ? nil : appendedOutput,
                sealsAssistantBoundary: sealsAssistantBoundary
            )
            await handleCodexNativeEvent(.commandExecutionRunning(update), session: session, dispatchedOnEventTask: false)
        }
    }
#endif
