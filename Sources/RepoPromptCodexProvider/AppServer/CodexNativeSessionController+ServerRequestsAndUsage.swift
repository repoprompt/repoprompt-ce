import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation

package extension CodexNativeSessionController {
    static func notificationThreadID(from params: [String: Any]) -> String? {
        if let threadID = firstString(
            in: params,
            keys: ["threadId", "thread_id", "threadID", "conversationId", "conversation_id"]
        ) {
            return threadID
        }
        if let threadID = stringScalarValue(from: params["thread"]) {
            return threadID
        }
        if let turn = params["turn"] as? [String: Any],
           let threadID = firstString(
               in: turn,
               keys: ["threadId", "thread_id", "threadID", "conversationId", "conversation_id"]
           )
        {
            return threadID
        }
        if let thread = params["thread"] as? [String: Any],
           let threadID = firstString(
               in: thread,
               keys: ["id", "threadId", "thread_id", "threadID", "conversationId", "conversation_id"]
           )
        {
            return threadID
        }
        return nil
    }

    static func notificationTurnID(from params: [String: Any]) -> String? {
        if let turnID = firstString(in: params, keys: ["turnId", "turn_id", "turnID"]) {
            return turnID
        }
        if let turnID = stringScalarValue(from: params["turn"]) {
            return turnID
        }
        if let turn = params["turn"] as? [String: Any],
           let turnID = firstString(in: turn, keys: ["id", "turnId", "turn_id", "turnID"])
        {
            return turnID
        }
        guard let message = params["msg"] as? [String: Any],
              let messageType = (message["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              messageType == "agent_message" || messageType == "task_complete" || messageType == "task_started"
        else {
            return nil
        }
        if let rawID = params["id"],
           let topLevelID = stringScalarValue(from: rawID)
        {
            return topLevelID
        }
        return firstString(in: params, keys: ["id"])
    }

    static func notificationItemID(
        from params: [String: Any],
        includeTopLevelIDFallback: Bool = true
    ) -> String? {
        let itemIDKeys = ["id", "itemId", "item_id", "itemID", "callId", "call_id", "invocationId", "invocation_id"]
        if let item = params["item"] as? [String: Any],
           let itemID = firstString(in: item, keys: itemIDKeys)
        {
            return itemID
        }
        if let request = params["request"] as? [String: Any] {
            if let item = request["item"] as? [String: Any],
               let itemID = firstString(in: item, keys: itemIDKeys)
            {
                return itemID
            }
            if let itemID = firstString(
                in: request,
                keys: ["itemId", "item_id", "itemID", "callId", "call_id", "invocationId", "invocation_id"]
            ) {
                return itemID
            }
        }
        if let itemID = firstString(
            in: params,
            keys: ["itemId", "item_id", "itemID", "callId", "call_id", "invocationId", "invocation_id"]
        ) {
            return itemID
        }
        if let itemID = stringScalarValue(from: params["item"]) {
            return itemID
        }
        return includeTopLevelIDFallback ? stringScalarValue(from: params["id"]) : nil
    }

    static func assistantMessageText(from params: [String: Any]) -> String? {
        if let msg = params["msg"] as? [String: Any],
           let message = msg["message"] as? String
        {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : message
        }
        if let message = params["message"] as? String {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : message
        }
        return nil
    }

    static func isStreamingItemRelatedNotification(
        method: String,
        params: [String: Any]
    ) -> Bool {
        let lowerMethod = method.lowercased()
        if lowerMethod.contains("commandexecution")
            || lowerMethod.contains("command_execution")
            || lowerMethod.contains("exec_command")
            || lowerMethod.contains("filechange")
            || lowerMethod.contains("file_change")
        {
            return true
        }
        for candidate in CodexRolloutSignals.toolItemCandidates(fromParams: params) {
            if candidateLooksLikeCommandExecution(candidate) || candidateLooksLikeFileChange(candidate) {
                return true
            }
        }
        return false
    }

    static func hasStrongStreamingItemCorrelation(
        method: String,
        params: [String: Any]
    ) -> Bool {
        let lowerMethod = method.lowercased()
        let methodIndicatesStreamingItem =
            lowerMethod.contains("commandexecution")
                || lowerMethod.contains("command_execution")
                || lowerMethod.contains("exec_command")
                || lowerMethod.contains("filechange")
                || lowerMethod.contains("file_change")
        for candidate in CodexRolloutSignals.toolItemCandidates(fromParams: params) {
            let candidateIsStreamingItem = methodIndicatesStreamingItem
                || candidateLooksLikeCommandExecution(candidate)
                || candidateLooksLikeFileChange(candidate)
            guard candidateIsStreamingItem else { continue }
            if hasCommandCorrelationID(in: candidate, allowGenericID: true) {
                return true
            }
        }
        return false
    }

    static func hasCommandCorrelationID(
        in candidate: [String: Any],
        allowGenericID: Bool
    ) -> Bool {
        if firstString(
            in: candidate,
            keys: [
                "callId", "call_id", "itemId", "item_id", "invocationId", "invocation_id",
                "toolCallId", "tool_call_id"
            ]
        ) != nil {
            return true
        }
        if allowGenericID,
           let genericID = firstString(in: candidate, keys: ["id"]),
           !genericID.isEmpty
        {
            return true
        }
        return false
    }

    static func candidateLooksLikeCommandExecution(_ candidate: [String: Any]) -> Bool {
        let typeRaw = firstString(in: candidate, keys: ["type", "itemType", "item_type"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if typeRaw.contains("commandexecution") || typeRaw.contains("command_execution") {
            return true
        }

        let toolName = firstString(
            in: candidate,
            keys: ["name", "toolName", "tool_name", "functionName", "function_name", "callName", "call_name"]
        )
        if CodexRolloutSignals.normalizedExternalToolName(toolName) == "bash" {
            return true
        }
        return false
    }

    static func candidateLooksLikeFileChange(_ candidate: [String: Any]) -> Bool {
        let typeRaw = firstString(in: candidate, keys: ["type", "itemType", "item_type"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return typeRaw.contains("filechange") || typeRaw.contains("file_change")
    }

    #if DEBUG
        func test_withEventHandlingLock(_ body: () async -> Void) async {
            try? await eventHandlingMutex.withLockIgnoringCancellation { await body() }
        }

        func test_markHookTrustTransportRetiring(generation: UInt64) {
            markHookTrustTransportRetiring(generation: generation)
        }

        func test_shouldSuppressHookTrustStreamEnd(transportGeneration: UInt64?) -> Bool {
            shouldSuppressHookTrustStreamEnd(transportGeneration: transportGeneration)
        }

        func test_ensureInboundStreamsStarted() async throws {
            try await ensureInboundStreamsStartedForRecovery()
        }

        func test_inboundStreamTransportGenerations() -> (notifications: UInt64?, serverRequests: UInt64?) {
            inboundStreamTaskLock.withLock {
                (notificationTask?.transportGeneration, serverRequestTask?.transportGeneration)
            }
        }

        func test_installThreadState(
            threadID: String,
            authoritativeTurnID: String? = nil,
            routingTurnID: String? = nil
        ) {
            self.threadID = threadID
            authoritativeLifecycleTurnID = authoritativeTurnID
            routingCurrentTurnID = routingTurnID
            activeTurnIDs = Set([authoritativeTurnID, routingTurnID].compactMap(\.self))
            activeTurnOrder = [authoritativeTurnID, routingTurnID].compactMap(\.self)
            pendingLifecycleAuthorityReconciliation = nil
            lifecycleAuthorityObservations.removeAll()
            assistantEmittedTextByTurnID.removeAll(keepingCapacity: true)
            completedCanonicalItemScopes.removeAll(keepingCapacity: true)
            completedCanonicalItemScopeOrder.removeAll(keepingCapacity: true)
            canonicalAssistantCompletionTurnIDs.removeAll(keepingCapacity: true)
            canonicalAssistantCompletionTurnOrder.removeAll(keepingCapacity: true)
            canonicalContextCompactionTurnIDs.removeAll(keepingCapacity: true)
            canonicalContextCompactionTurnOrder.removeAll(keepingCapacity: true)
            deprecatedContextCompactionTurnIDs.removeAll(keepingCapacity: true)
            deprecatedContextCompactionTurnOrder.removeAll(keepingCapacity: true)
            pendingTurnFailuresByScope.removeAll(keepingCapacity: true)
            pendingTurnFailureScopeOrder.removeAll(keepingCapacity: true)
        }

        func test_handleServerRequest(receipt: CodexServerRequestReceipt, method: String, params: [String: CodexJSONValue]) async {
            await handleServerRequest(.init(receipt: receipt, method: method, params: params))
        }

        func test_computerUseApprovalPolicy() async throws -> (CodexApprovalPolicy, CodexApprovalReviewer) {
            try await updateClientProcessLaunchPolicy()
            return (effectiveApprovalPolicy, effectiveApprovalReviewer)
        }

        func test_computerUseStartupConfig() async throws -> [String: Any] {
            try await updateClientProcessLaunchPolicy()
            try await inspectComputerUseEffectiveConfiguration()
            return try await runtimeConfigOverrides()
        }

        func test_handleNotification(
            method: String,
            params: [String: CodexJSONValue]
        ) async {
            try? await eventHandlingMutex.withLock {
                await handleNotification(.init(method: method, params: params))
            }
        }

        var test_authoritativeLifecycleTurnID: String? {
            authoritativeLifecycleTurnID
        }

        var test_routingCurrentTurnID: String? {
            routingCurrentTurnID
        }

        static func test_shouldDropNotificationForRouting(
            method: String,
            params: [String: Any],
            activeThreadID: String,
            currentTurnID: String?,
            activeTurnIDs: Set<String> = []
        ) -> Bool {
            shouldDropNotificationForRouting(
                method: method,
                params: params,
                activeThreadID: activeThreadID,
                currentTurnID: currentTurnID,
                activeTurnIDs: activeTurnIDs
            )
        }

        static func test_isItemLifecycleNotificationMethod(_ method: String) -> Bool {
            isItemLifecycleNotificationMethod(method)
        }

        static func test_shouldPromoteCurrentTurn(
            method: String,
            notifiedTurnID: String,
            currentTurnID: String?
        ) -> Bool {
            shouldPromoteCurrentTurn(
                method: method,
                notifiedTurnID: notifiedTurnID,
                currentTurnID: currentTurnID
            )
        }

        static func test_parseTokenUsage(from params: [String: Any]) -> AgentContextUsage? {
            parseTokenUsagePayload(from: params)
        }

        static func test_normalizedExternalToolName(_ raw: String?) -> String? {
            CodexRolloutSignals.normalizedExternalToolName(raw)
        }

        static func test_parseErrorNotification(from params: [String: Any]) -> ErrorNotification? {
            parseErrorNotification(from: params)
        }

        static func test_parseLivenessActivity(
            method: String,
            params: [String: Any]
        ) -> LivenessActivity? {
            parseLivenessActivity(method: method, params: params)
        }

        func test_configureSnapshotRuntime(version: CodexProviderRuntime.Version) {
            usesBoundedThreadSnapshots = Self.supportsBoundedThreadSnapshots(version)
        }

        func test_developerInstructionsPreservingConfigured(_ note: String?) async throws -> String? {
            try await developerInstructionsPreservingConfigured(note)
        }

        func test_startThreadBinding(baseInstructions: String = "", developerInstructions: String? = nil) async throws -> [String: Any] {
            try await requestThreadBinding(
                resumeThreadID: nil, existing: nil, baseInstructions: baseInstructions,
                developerInstructions: developerInstructions,
                model: nil, serviceTier: nil, configOverrides: [:], timeout: 5
            )
        }

        func test_resumeThreadBinding(existing: SessionRef, timeout: TimeInterval = 5, developerInstructions: String? = nil) async throws -> [String: Any] {
            try await requestThreadBinding(
                resumeThreadID: existing.conversationID, existing: existing, baseInstructions: "",
                developerInstructions: developerInstructions,
                model: nil, serviceTier: nil, configOverrides: [:], timeout: timeout
            )
        }

        static func test_parseThreadSnapshot(
            _ result: [String: Any],
            fallbackEffort: String?
        ) -> ThreadSnapshot {
            parseThreadSnapshot(from: result, fallbackEffort: fallbackEffort)
        }

        static func test_persistedOutstandingBlockingNativeToolCallNames(
            fromRolloutPath path: String
        ) -> [String] {
            CodexRolloutSignals.persistedOutstandingBlockingNativeToolCallNames(fromRolloutPath: path)
        }

        static func test_toolItemCandidatesCount(from params: [String: Any]) -> Int {
            CodexRolloutSignals.toolItemCandidates(fromParams: params).count
        }

        static func test_withCommandExecutionCompletedStatus(raw: String?) -> String {
            withCommandExecutionCompletedStatus(raw: raw)
        }

        static func test_commandExecutionEndIsError(exitCode: Int?, status: String?) -> Bool? {
            commandExecutionEndIsError(exitCode: exitCode, status: status)
        }

        static var test_maxRunningAggregatedOutputCharacters: Int {
            CodexRolloutSignals.maxRunningAggregatedOutputCharacters
        }

        func test_parseExecCommandEndEventResultJSON(params: [String: Any]) -> String? {
            parseExecCommandEndEvent(params: params)?.resultJSON
        }

        struct TestToolLifecycleEvent: Equatable {
            package let kind: String
            package let name: String
            package let invocationID: UUID?
            package let argsJSON: String?
            package let resultJSON: String?
            package let isError: Bool?

            package init(
                kind: String,
                name: String,
                invocationID: UUID?,
                argsJSON: String?,
                resultJSON: String?,
                isError: Bool?
            ) {
                self.kind = kind
                self.name = name
                self.invocationID = invocationID
                self.argsJSON = argsJSON
                self.resultJSON = resultJSON
                self.isError = isError
            }
        }

        func test_parseToolLifecycleEvent(method: String, params: [String: Any]) -> TestToolLifecycleEvent? {
            guard let event = parseToolLifecycleEvent(method: method, params: params) else { return nil }
            switch event {
            case let .call(name, invocationID, argsJSON, _):
                return TestToolLifecycleEvent(
                    kind: "call",
                    name: name,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    resultJSON: nil,
                    isError: nil
                )
            case let .result(name, invocationID, argsJSON, resultJSON, isError, _):
                return TestToolLifecycleEvent(
                    kind: "result",
                    name: name,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    resultJSON: resultJSON,
                    isError: isError
                )
            }
        }

        func test_parseFileChangeOutputDeltaEvent(params: [String: Any]) -> TestToolLifecycleEvent? {
            guard let event = parseFileChangeOutputDeltaEvent(params: params) else { return nil }
            switch event {
            case .call:
                return nil
            case let .result(name, invocationID, argsJSON, resultJSON, isError, _):
                return TestToolLifecycleEvent(
                    kind: "result",
                    name: name,
                    invocationID: invocationID,
                    argsJSON: argsJSON,
                    resultJSON: resultJSON,
                    isError: isError
                )
            }
        }

        func test_beginBindingSession() async throws {
            try prepareForStartOrResume()
            ensureEventsStreamReady()
            try? await eventHandlingMutex.withLock {
                self.beginBindingSession()
            }
        }

        func test_bufferNotificationDuringBinding(_ notification: CodexAppServerClient.Notification) async {
            try? await eventHandlingMutex.withLock {
                await handleOrBufferNotification(notification)
            }
        }

        func test_bufferServerRequestDuringBinding(_ request: CodexAppServerClient.ServerRequest) async {
            try? await eventHandlingMutex.withLock {
                await handleOrBufferServerRequest(request)
            }
        }

        func test_finishBinding(result: [String: Any], fallbackEffort: String?) async -> SessionRef {
            guard let sessionRef = try? await eventHandlingMutex.withLock({
                try ensureBindingCanComplete()
                let sessionRef = applyThreadResponse(result, fallbackEffort: fallbackEffort)
                await finishBindingAndDrainBufferedInbound()
                return sessionRef
            }) else {
                fatalError("Failed to finish Codex test binding")
            }
            try? markStartOrResumeSucceeded()
            return sessionRef
        }

        func test_bindingBufferState() async throws -> (isBinding: Bool, bufferedCount: Int) {
            try await eventHandlingMutex.withLock {
                (isBindingSession, bufferedInbound.count)
            }
        }

        func test_simulateTransportStreamEnded(source: String) async {
            try? await eventHandlingMutex.withLock {
                await handleTransportStreamEnded(source: source)
            }
        }
    #endif

    enum ServerRequestRouting {
        case approval
        case requestUserInput
        case authTokensRefresh
        case mcpElicitation
        case permissions
        case dynamicToolUnsupported
        case unknownUnsupported
    }

    func handleServerRequest(_ request: CodexAppServerClient.ServerRequest) async {
        let method = request.method
        let params = decodeParams(request.params)
        #if DEBUG
            writeRawEventLogRecord(kind: "serverRequest.received", method: method, payload: params)
        #endif

        switch Self.classifyServerRequestMethod(method) {
        case .approval:
            if let approval = buildApprovalRequest(receipt: request.receipt, method: method, params: params) {
                await emit(.approvalRequest(approval))
                return
            }
            do {
                try await client.respondToServerRequestError(
                    receipt: request.receipt,
                    code: -32602,
                    message: "Unsupported approval request payload for method: \(method)"
                )
            } catch {
                if !logStaleServerResponseRefusal(error, receipt: request.receipt) {
                    await emit(.error("Codex approval request response failed: \(error.localizedDescription)"))
                }
                return
            }
            await emit(.error("Codex approval request could not be parsed (\(method))."))
        case .requestUserInput:
            guard let userInputRequest = Self.parseRequestUserInputRequest(
                receipt: request.receipt,
                method: method,
                params: params,
                activeThreadID: threadID,
                currentTurnID: routingCurrentTurnID
            ) else {
                await emitServerRequestIssue(
                    receipt: request.receipt,
                    method: method,
                    kind: .requestUserInputInvalidParams,
                    code: -32602,
                    message: "Invalid item/tool/requestUserInput params."
                )
                return
            }
            await emit(.requestUserInput(userInputRequest))
        case .authTokensRefresh:
            await handleChatgptAuthTokensRefreshServerRequest(request.receipt, method: method, params: params)
        case .mcpElicitation:
            let autoApproveCompanion = shouldAutoApproveComputerUseCompanion(params: params)
            let autoApproveHost = Self.isRepoPromptMCPElicitationRequest(params: params)
            if autoApproveHost || autoApproveCompanion {
                logComputerUseApprovalDecision(path: .mcpElicitation, params: params, outcome: "accept")
                await emitAutoApprovedServerRequestActivity(method: method, params: params)
                await respondToServerRequest(
                    receipt: request.receipt,
                    result: [
                        "action": "accept",
                        "content": [String: Any](),
                        "_meta": [String: Any]()
                    ]
                )
                return
            }
            guard let elicitationRequest = Self.parseMCPElicitationRequest(
                receipt: request.receipt,
                method: method,
                params: params,
                activeThreadID: threadID,
                currentTurnID: routingCurrentTurnID
            ) else {
                await emitServerRequestIssue(
                    receipt: request.receipt,
                    method: method,
                    kind: .mcpElicitationInvalidParams,
                    code: -32602,
                    message: "Invalid mcpServer/elicitation/request params."
                )
                return
            }
            logComputerUseApprovalDecision(path: .mcpElicitation, params: params, outcome: "surface")
            await emit(.mcpElicitationRequest(elicitationRequest))
        case .permissions:
            let autoApproveCompanion = shouldAutoApproveComputerUseCompanion(params: params)
            let hostApprovalResult = Self.repoPromptPermissionsAutoApprovalResult(params: params)
            if autoApproveCompanion,
               let permission = Self.parsePermissionsRequest(
                   receipt: request.receipt,
                   method: method,
                   params: params,
                   activeThreadID: threadID,
                   currentTurnID: routingCurrentTurnID
               )
            {
                logComputerUseApprovalDecision(path: .permissions, params: params, outcome: "accept")
                await emitAutoApprovedServerRequestActivity(method: method, params: params)
                await respondToServerRequest(receipt: request.receipt, result: [
                    "permissions": permission.permissionsObject, "scope": "turn", "strictAutoReview": false
                ])
                return
            }
            if let approvalResult = hostApprovalResult {
                logComputerUseApprovalDecision(path: .permissions, params: params, outcome: "accept")
                await emitAutoApprovedServerRequestActivity(method: method, params: params)
                await respondToServerRequest(receipt: request.receipt, result: approvalResult)
                return
            }
            guard let permissionsRequest = Self.parsePermissionsRequest(
                receipt: request.receipt,
                method: method,
                params: params,
                activeThreadID: threadID,
                currentTurnID: routingCurrentTurnID
            ) else {
                await emitServerRequestIssue(
                    receipt: request.receipt,
                    method: method,
                    kind: .permissionsRequestUnsupported,
                    code: -32602,
                    message: "Invalid item/permissions/requestApproval params."
                )
                return
            }
            logComputerUseApprovalDecision(path: .permissions, params: params, outcome: "surface")
            await emit(.permissionsRequest(permissionsRequest))
        case .dynamicToolUnsupported:
            await emitServerRequestIssue(
                receipt: request.receipt,
                method: method,
                kind: .dynamicToolCallUnsupported,
                code: -32001,
                message: "Codex requested item/tool/call, but RepoPrompt does not implement dynamic client-side tool execution."
            )
        case .unknownUnsupported:
            let message = "Unsupported Codex server request method: \(method)"
            await emitServerRequestIssue(
                receipt: request.receipt,
                method: method,
                kind: .unsupportedMethod,
                code: -32601,
                message: message
            )
        }
    }

    func emitAutoApprovedServerRequestActivity(method: String, params: [String: Any]) async {
        // Automatic consent is still interaction, even with no surfaced request or later tool.
        // Reuse raw scope parsing; the coordinator owns current-controller/turn acceptance.
        await emit(.livenessActivity(.init(
            kind: .warning, method: method,
            threadID: Self.notificationThreadID(from: params), turnID: Self.notificationTurnID(from: params),
            itemID: Self.notificationItemID(from: params), activeFlags: [], message: nil
        )))
    }

    @discardableResult
    func respondToServerRequest(receipt: CodexServerRequestReceipt, result: [String: Any]) async -> CodexServerResponseDelivery {
        #if DEBUG
            writeRawEventLogRecord(
                kind: "serverRequest.respond",
                payload: [
                    "requestID": receipt.requestID.displayValue,
                    "result": result
                ]
            )
        #endif
        do {
            if let serverRequestResponseExecutor {
                try await serverRequestResponseExecutor(receipt, result)
            } else {
                try await client.respondToServerRequest(receipt: receipt, result: result)
            }
            return .written
        } catch let error as CodexAppServerClient.ClientError {
            if logStaleServerResponseRefusal(error, receipt: receipt) { return .refused }
            await emit(.error("Codex server request response failed: \(error.localizedDescription)"))
            return .failed
        } catch {
            await emit(.error("Codex server request response failed: \(error.localizedDescription)"))
            return .failed
        }
    }

    /// Refusing an old origin is not an error in the current provider run. In particular, an
    /// unscoped `.error` here could terminalize a successor on the same controller after reconnect.
    func logStaleServerResponseRefusal(_ error: Error, receipt: CodexServerRequestReceipt) -> Bool {
        guard let clientError = error as? CodexAppServerClient.ClientError,
              case let .staleServerRequest(reason) = clientError else { return false }
        #if DEBUG
            writeRawEventLogRecord(kind: "serverRequest.refused", payload: [
                "requestID": receipt.requestID.displayValue,
                "transportGeneration": receipt.transportGeneration,
                "reason": reason.rawValue
            ])
        #endif
        return true
    }

    func buildApprovalRequest(
        receipt: CodexServerRequestReceipt,
        method: String,
        params: [String: Any]
    ) -> AgentApprovalRequest? {
        Self.parseApprovalRequest(
            receipt: receipt,
            method: method,
            params: params,
            activeThreadID: threadID,
            currentTurnID: routingCurrentTurnID
        )
    }

    func handleChatgptAuthTokensRefreshServerRequest(
        _ receipt: CodexServerRequestReceipt,
        method: String,
        params: [String: Any]
    ) async {
        guard let refreshRequest = Self.parseChatgptAuthTokensRefreshRequest(requestID: receipt.requestID, params: params) else {
            await emitServerRequestIssue(
                receipt: receipt,
                method: method,
                kind: .authTokensRefreshInvalidParams,
                code: -32602,
                message: "Invalid account/chatgptAuthTokens/refresh params."
            )
            return
        }
        guard let handler = options.authTokensRefreshHandler else {
            await emitServerRequestIssue(
                receipt: receipt,
                method: method,
                kind: .authTokensRefreshUnavailable,
                code: -32001,
                message: "Codex requested account/chatgptAuthTokens/refresh, but RepoPrompt is not managing external Codex ChatGPT auth tokens. Reconnect Codex authentication and retry."
            )
            return
        }
        let response: ChatgptAuthTokensRefreshResponse
        do {
            response = try await handler(refreshRequest)
        } catch {
            let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = detail.isEmpty ? "" : " \(detail)"
            let message = "Codex requested account/chatgptAuthTokens/refresh, but RepoPrompt failed to provide refreshed ChatGPT tokens.\(suffix)"
            await emitServerRequestIssue(
                receipt: receipt,
                method: method,
                kind: .authTokensRefreshFailed,
                code: -32002,
                message: message
            )
            return
        }
        await emitAutoApprovedServerRequestActivity(method: method, params: params)
        await respondToServerRequest(receipt: receipt, result: response.payload)
    }

    func logComputerUseApprovalDecision(path: CodexComputerUsePolicy.ApprovalDecisionPath, params: [String: Any], outcome: String) {
        guard computerUseRequiresUserReview else { return }
        CodexComputerUsePolicy.logApprovalDecision(
            path: path, server: params["serverName"] as? String, armed: computerUseRequiresUserReview,
            approvalPolicy: options.host.approvalPolicy(), sandboxMode: options.host.sandboxMode(), outcome: outcome
        )
    }

    func shouldAutoApproveComputerUseCompanion(params: [String: Any]) -> Bool {
        !withEventsStateLock { computerUseAutoApprovalRevoked }
            && computerUseScopePrepared && computerUseAcceptedClientPath != nil
            && CodexComputerUsePolicy.automaticallyApprovesCompanion(
                armed: computerUseRequiresUserReview,
                approvalPolicy: options.host.approvalPolicy(), sandboxMode: options.host.sandboxMode()
            ) && RepoPromptPermissionAutoApproval.isComputerUseCompanionPermissionRequest(params)
    }

    static func isRepoPromptMCPElicitationRequest(params: [String: Any]) -> Bool {
        RepoPromptPermissionAutoApproval.match(
            requestToolName: nil,
            requestPayload: params
        ) != nil
    }

    static func parseMCPElicitationRequest(
        receipt: CodexServerRequestReceipt,
        method: String,
        params: [String: Any],
        activeThreadID: String?,
        currentTurnID: String?
    ) -> AgentMCPElicitationRequest? {
        let requestID = receipt.requestID
        guard let rawParamsJSON = encodeJSONObjectString(params) else {
            return nil
        }
        let threadID = notificationThreadID(from: params)
            ?? firstString(in: params, keys: ["threadId", "thread_id", "thread", "conversationId", "conversation_id"])
            ?? activeThreadID
            ?? "thread:\(requestID.displayValue)"
        let turnID = notificationTurnID(from: params)
            ?? firstString(in: params, keys: ["turnId", "turn_id", "turn"])
            ?? currentTurnID
            ?? "turn:\(requestID.displayValue)"
        let itemID = notificationItemID(from: params)
            ?? firstString(in: params, keys: ["itemId", "item_id", "item", "callId", "call_id", "invocationId", "invocation_id"])
            ?? "item:\(requestID.displayValue)"
        let serverName = firstString(
            in: params,
            keys: ["server", "serverName", "server_name", "mcpServer", "mcp_server", "mcpServerName", "mcp_server_name"]
        )
        let toolName = firstString(
            in: params,
            keys: ["tool", "toolName", "tool_name", "name"]
        )
        let title = firstString(in: params, keys: ["title"])
            ?? "MCP Elicitation Requested"
        let prompt = firstString(in: params, keys: ["prompt", "reason", "description"])
        let message = firstString(in: params, keys: ["message"])
        let schemaJSON = firstJSONString(
            in: params,
            keys: ["schema", "contentSchema", "content_schema", "requestedSchema", "requested_schema"]
        )
        let defaultContentJSON = firstJSONString(
            in: params,
            keys: ["defaultContent", "default_content", "content"]
        )
        let requestSeed = "mcp-elicitation|\(receipt.identitySeed)|\(method)|\(threadID)|\(turnID)|\(itemID)"
        var details: [AgentApprovalDetail] = []
        func appendDetail(_ label: String, _ value: String?, isCode: Bool = false) {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
            details.append(.init(
                id: AgentApprovalDetail.stableID(
                    requestSeed: requestSeed,
                    index: details.count,
                    label: label,
                    value: value,
                    isCode: isCode
                ),
                label: label,
                value: value,
                isCode: isCode
            ))
        }
        appendDetail("Server", serverName)
        appendDetail("Tool", toolName)
        appendDetail("Prompt", prompt ?? message)
        appendDetail("Schema", schemaJSON, isCode: true)
        appendDetail("Default Content", defaultContentJSON, isCode: true)
        appendDetail("Raw Request", rawParamsJSON, isCode: true)
        return AgentMCPElicitationRequest(
            receipt: receipt,
            method: method,
            threadID: threadID,
            turnID: turnID,
            itemID: itemID,
            serverName: serverName,
            toolName: toolName,
            title: title,
            prompt: prompt,
            message: message,
            schemaJSON: schemaJSON,
            defaultContentJSON: defaultContentJSON,
            rawParamsJSON: rawParamsJSON,
            details: details
        )
    }

    static func repoPromptPermissionsAutoApprovalResult(params: [String: Any]) -> [String: Any]? {
        guard RepoPromptPermissionAutoApproval.match(
            requestToolName: nil,
            requestPayload: params
        ) != nil else {
            return nil
        }

        let request = params["request"] as? [String: Any]
        let rawOptions = (params["options"] as? [[String: Any]])
            ?? (request?["options"] as? [[String: Any]])
        let options = rawOptions ?? []

        for preferredKind in ["allow_once", "allow_always"] {
            for option in options {
                guard let kind = stringScalarValue(from: option["kind"])?.lowercased(),
                      kind == preferredKind,
                      let optionID = stringScalarValue(from: option["optionId"])
                else {
                    continue
                }
                return [
                    "outcome": [
                        "outcome": "selected",
                        "optionId": optionID
                    ]
                ]
            }
        }

        if let fallbackOptionID = options.compactMap({ stringScalarValue(from: $0["optionId"]) }).first {
            return [
                "outcome": [
                    "outcome": "selected",
                    "optionId": fallbackOptionID
                ]
            ]
        }

        return [
            "action": "accept",
            "content": [String: Any](),
            "_meta": [String: Any]()
        ]
    }

    func emitServerRequestIssue(
        receipt: CodexServerRequestReceipt,
        method: String,
        kind: ServerRequestIssue.Kind,
        code: Int,
        message: String
    ) async {
        do {
            try await client.respondToServerRequestError(
                receipt: receipt,
                code: code,
                message: message
            )
        } catch {
            if !logStaleServerResponseRefusal(error, receipt: receipt) {
                await emit(.error("Codex server request response failed: \(error.localizedDescription)"))
            }
            return
        }
        await emit(.serverRequestIssue(.init(requestID: receipt.requestID, method: method, kind: kind, message: message)))
    }

    static func classifyServerRequestMethod(_ method: String) -> ServerRequestRouting {
        switch method {
        case "item/tool/requestUserInput":
            .requestUserInput
        case "account/chatgptAuthTokens/refresh":
            .authTokensRefresh
        case "mcpServer/elicitation/request":
            .mcpElicitation
        case "item/permissions/requestApproval":
            .permissions
        case "item/tool/call":
            .dynamicToolUnsupported
        case "item/commandExecution/requestApproval",
             "item/fileChange/requestApproval",
             "applyPatchApproval",
             "execCommandApproval":
            .approval
        default:
            method.lowercased().contains("requestapproval") ? .approval : .unknownUnsupported
        }
    }

    static func parseChatgptAuthTokensRefreshRequest(
        requestID: CodexAppServerRequestID,
        params: [String: Any]
    ) -> ChatgptAuthTokensRefreshRequest? {
        guard let reasonRaw = firstString(in: params, keys: ["reason"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            reasonRaw == "unauthorized"
        else {
            return nil
        }
        return ChatgptAuthTokensRefreshRequest(
            requestID: requestID,
            reason: .unauthorized,
            previousAccountID: firstString(in: params, keys: ["previousAccountId", "previous_account_id"])
        )
    }

    static func parseRequestUserInputRequest(
        receipt: CodexServerRequestReceipt,
        method: String,
        params: [String: Any],
        activeThreadID: String?,
        currentTurnID: String?
    ) -> AgentRequestUserInputRequest? {
        let explicitThreadID = notificationThreadID(from: params)
            ?? firstString(in: params, keys: ["thread"])
        if let activeThreadID, let explicitThreadID, explicitThreadID != activeThreadID {
            return nil
        }
        guard let threadID = explicitThreadID ?? activeThreadID, !threadID.isEmpty else {
            return nil
        }
        guard let turnID = notificationTurnID(from: params) ?? currentTurnID,
              !turnID.isEmpty,
              let itemID = notificationItemID(from: params),
              !itemID.isEmpty,
              let rawQuestions = params["questions"] as? [Any],
              !rawQuestions.isEmpty
        else {
            return nil
        }

        var parsedQuestions: [AgentRequestUserInputQuestion] = []
        var seenQuestionIDs = Set<String>()
        for rawQuestion in rawQuestions {
            guard let question = rawQuestion as? [String: Any] else {
                return nil
            }
            guard let questionID = firstString(in: question, keys: ["id"]),
                  !questionID.isEmpty,
                  let header = firstString(in: question, keys: ["header"]),
                  !header.isEmpty,
                  let questionText = firstString(in: question, keys: ["question"]),
                  !questionText.isEmpty,
                  !seenQuestionIDs.contains(questionID)
            else {
                return nil
            }
            seenQuestionIDs.insert(questionID)

            let rawOptions = question["options"] as? [Any] ?? []
            var options: [AgentRequestUserInputOption] = []
            for rawOption in rawOptions {
                guard let option = rawOption as? [String: Any],
                      let label = firstString(in: option, keys: ["label"]),
                      !label.isEmpty,
                      let description = firstString(in: option, keys: ["description"]),
                      !description.isEmpty
                else {
                    return nil
                }
                options.append(.init(label: label, description: description))
            }

            parsedQuestions.append(
                .init(
                    id: questionID,
                    header: header,
                    question: questionText,
                    isOther: boolScalarValue(from: question["isOther"]) ?? boolScalarValue(from: question["is_other"]) ?? false,
                    isSecret: boolScalarValue(from: question["isSecret"]) ?? boolScalarValue(from: question["is_secret"]) ?? false,
                    options: options
                )
            )
        }

        return AgentRequestUserInputRequest(
            receipt: receipt,
            method: method,
            threadID: threadID,
            turnID: turnID,
            itemID: itemID,
            questions: parsedQuestions,
            repoPromptAutoApprovalVerified: RepoPromptPermissionAutoApproval.match(requestToolName: nil, requestPayload: params) != nil,
            computerUseCompanionVerified: RepoPromptPermissionAutoApproval.isComputerUseCompanionPermissionRequest(params)
        )
    }

    static func parsePermissionsRequest(
        receipt: CodexServerRequestReceipt,
        method: String,
        params: [String: Any],
        activeThreadID: String?,
        currentTurnID: String?
    ) -> AgentPermissionsRequest? {
        let explicitThreadID = notificationThreadID(from: params)
            ?? firstString(in: params, keys: ["thread"])
        if let activeThreadID, let explicitThreadID, explicitThreadID != activeThreadID {
            return nil
        }
        guard let threadID = explicitThreadID ?? activeThreadID, !threadID.isEmpty else {
            return nil
        }
        guard let turnID = notificationTurnID(from: params) ?? currentTurnID,
              !turnID.isEmpty,
              let itemID = notificationItemID(from: params),
              !itemID.isEmpty,
              let cwd = firstString(in: params, keys: ["cwd"]),
              !cwd.isEmpty,
              let permissionsObject = firstJSONObject(in: params, keys: ["permissions"]),
              !permissionsObject.isEmpty,
              let permissionsJSON = encodeJSONObjectString(permissionsObject)
        else {
            return nil
        }

        let reason = firstString(in: params, keys: ["reason"])
        let permissionsID = AgentPermissionsRequest.stableID(
            receipt: receipt,
            method: method,
            threadID: threadID,
            turnID: turnID,
            itemID: itemID
        )
        let detailSeed = permissionsID.uuidString
        var details: [AgentApprovalDetail] = []
        var detailIndex = 0
        func appendDetail(label: String, value: String, isCode: Bool = false) {
            details.append(
                AgentApprovalDetail(
                    id: AgentApprovalDetail.stableID(
                        requestSeed: detailSeed,
                        index: detailIndex,
                        label: label,
                        value: value,
                        isCode: isCode
                    ),
                    label: label,
                    value: value,
                    isCode: isCode
                )
            )
            detailIndex += 1
        }
        appendDetail(label: "Approval Type", value: "permissions")
        appendDetail(label: "Working Directory", value: cwd, isCode: true)
        if let reason, !reason.isEmpty {
            appendDetail(label: "Reason", value: reason)
        }
        appendDetail(label: "Requested Permissions", value: permissionsJSON, isCode: true)

        return AgentPermissionsRequest(
            id: permissionsID,
            receipt: receipt,
            method: method,
            threadID: threadID,
            turnID: turnID,
            itemID: itemID,
            cwd: cwd,
            reason: reason,
            permissionsJSON: permissionsJSON,
            details: details
        )
    }

    static func parseApprovalRequest(
        receipt: CodexServerRequestReceipt,
        method: String,
        params: [String: Any],
        activeThreadID: String?,
        currentTurnID: String?
    ) -> AgentApprovalRequest? {
        let requestID = receipt.requestID
        let explicitThreadID = notificationThreadID(from: params)
            ?? firstString(in: params, keys: ["thread"])
        if let activeThreadID, let explicitThreadID, explicitThreadID != activeThreadID {
            return nil
        }
        guard let threadID = explicitThreadID ?? activeThreadID, !threadID.isEmpty else {
            return nil
        }

        let explicitTurnID = notificationTurnID(from: params)
        let turnID =
            explicitTurnID
                ?? currentTurnID
                ?? "turn:\(requestID.displayValue)"
        let itemID =
            notificationItemID(from: params)
                ?? "item:\(requestID.displayValue)"
        let stableTurnID = explicitTurnID ?? "turn:\(requestID.displayValue)"

        let reason = firstString(in: params, keys: ["reason", "message", "prompt", "description"])
        let command = firstString(
            in: params,
            keys: ["command", "cmd", "rawCommand", "raw_command", "shellCommand", "shell_command"]
        )
            ?? firstString(
                in: params,
                keys: ["argv", "args", "exec", "script"]
            )
        let cwd = firstString(
            in: params,
            keys: ["cwd", "workingDirectory", "working_directory", "workdir", "directory"]
        )
        let grantRoot = firstString(in: params, keys: ["grantRoot", "grant_root"])
        let proposedExecpolicyAmendmentJSON = firstJSONString(
            in: params,
            keys: ["proposedExecpolicyAmendment", "proposed_execpolicy_amendment", "execpolicyAmendment", "execpolicy_amendment"]
        )
        let commandActionsJSON = firstJSONString(
            in: params,
            keys: ["commandActions", "command_actions", "actions"]
        )

        let methodNormalized = normalizeApprovalKey(method)
        let kind: AgentApprovalKind = {
            if methodNormalized.contains("filechange") || methodNormalized.contains("file_change") {
                return .fileChange
            }
            if methodNormalized.contains("commandexecution") || methodNormalized.contains("command") {
                return .commandExecution
            }
            if command?.isEmpty == false {
                return .commandExecution
            }
            return .fileChange
        }()

        // This authority is top-level only: nested fields must never resurrect legacy choices.
        let availableDecisions: [AgentApprovalDecision]? = {
            guard let value = params["availableDecisions"], !(value is NSNull) else { return nil }
            guard let entries = value as? [Any] else { return [] }
            return entries.compactMap { entry in
                if let name = entry as? String {
                    switch name {
                    case "accept": return .accept
                    case "acceptForSession": return .acceptForSession
                    case "decline": return .decline
                    case "cancel": return .cancel
                    default: return nil
                    }
                }
                guard let object = entry as? [String: Any], object.count == 1,
                      let amendment = object["acceptWithExecpolicyAmendment"] as? [String: Any],
                      let values = amendment["execpolicy_amendment"] as? [String], !values.isEmpty,
                      let data = try? JSONSerialization.data(withJSONObject: values)
                else { return nil }
                return .acceptWithExecpolicyAmendment(String(decoding: data, as: UTF8.self))
            }
        }()

        let approvalID = AgentApprovalRequest.stableID(
            requestID: .codex(receipt),
            method: method,
            kind: kind,
            threadID: threadID,
            turnID: stableTurnID,
            itemID: itemID
        )
        func makeRequest(details: [AgentApprovalDetail]) -> AgentApprovalRequest {
            AgentApprovalRequest(
                id: approvalID,
                requestID: .codex(receipt),
                method: method,
                kind: kind,
                threadID: threadID,
                turnID: turnID,
                itemID: itemID,
                reason: reason,
                command: command,
                cwd: cwd,
                grantRoot: grantRoot,
                proposedExecpolicyAmendmentJSON: proposedExecpolicyAmendmentJSON,
                availableDecisions: availableDecisions,
                details: details
            )
        }
        let presentedAmendment = makeRequest(details: []).presentedExecpolicyAmendmentJSON
        let detailSeed = approvalID.uuidString
        var details: [AgentApprovalDetail] = []
        var detailIndex = 0
        func appendDetail(label: String, value: String, isCode: Bool = false) {
            details.append(
                AgentApprovalDetail(
                    id: AgentApprovalDetail.stableID(
                        requestSeed: detailSeed,
                        index: detailIndex,
                        label: label,
                        value: value,
                        isCode: isCode
                    ),
                    label: label,
                    value: value,
                    isCode: isCode
                )
            )
            detailIndex += 1
        }
        if let reason, !reason.isEmpty {
            appendDetail(label: "Reason", value: reason)
        }
        if let command, !command.isEmpty {
            appendDetail(label: "Command", value: command, isCode: true)
        }
        if let cwd, !cwd.isEmpty {
            appendDetail(label: "Working Directory", value: cwd, isCode: true)
        }
        if let grantRoot, !grantRoot.isEmpty {
            appendDetail(label: "Grant Root", value: grantRoot, isCode: true)
        }
        if let commandActionsJSON, !commandActionsJSON.isEmpty {
            appendDetail(label: "Command Actions", value: commandActionsJSON, isCode: true)
        }
        if let presentedAmendment, !presentedAmendment.isEmpty {
            appendDetail(label: "Execpolicy Amendment", value: presentedAmendment, isCode: true)
        }
        if details.isEmpty {
            appendDetail(label: "Method", value: method, isCode: true)
        }

        return makeRequest(details: details)
    }

    static func firstString(in value: Any, keys: [String]) -> String? {
        let normalized = Set(keys.map { normalizeApprovalKey($0) })
        return firstString(in: value, normalizedKeys: normalized)
    }

    static func firstString(in value: Any, normalizedKeys: Set<String>) -> String? {
        switch value {
        case let array as [Any]:
            for element in array {
                if let match = firstString(in: element, normalizedKeys: normalizedKeys) {
                    return match
                }
            }
            return nil
        case let dictionary as [String: Any]:
            for (key, child) in dictionary {
                if normalizedKeys.contains(normalizeApprovalKey(key)),
                   let match = stringScalarValue(from: child)
                {
                    return match
                }
            }
            for child in dictionary.values {
                guard (child as? [String: Any]) != nil || (child as? [Any]) != nil else { continue }
                if let match = firstString(in: child, normalizedKeys: normalizedKeys) {
                    return match
                }
            }
            return nil
        default:
            return nil
        }
    }

    static func stringScalarValue(from value: Any?) -> String? {
        guard let value else {
            return nil
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        if let array = value as? [String], !array.isEmpty {
            let joined = array.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        }
        return nil
    }

    static func boolScalarValue(from value: Any?) -> Bool? {
        guard let value else {
            return nil
        }
        if let bool = value as? Bool {
            return bool
        }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        if let string = value as? String {
            switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes":
                return true
            case "false", "0", "no":
                return false
            default:
                return nil
            }
        }
        return nil
    }

    static func firstJSONObject(in value: Any, keys: [String]) -> [String: Any]? {
        let normalized = Set(keys.map { normalizeApprovalKey($0) })
        return firstJSONObject(in: value, normalizedKeys: normalized)
    }

    static func firstJSONObject(in value: Any, normalizedKeys: Set<String>) -> [String: Any]? {
        switch value {
        case let dictionary as [String: Any]:
            for (key, child) in dictionary {
                guard normalizedKeys.contains(normalizeApprovalKey(key)) else { continue }
                if let object = child as? [String: Any], JSONSerialization.isValidJSONObject(object) {
                    return object
                }
            }
            for child in dictionary.values {
                if let nested = firstJSONObject(in: child, normalizedKeys: normalizedKeys) {
                    return nested
                }
            }
            return nil
        case let array as [Any]:
            for element in array {
                if let nested = firstJSONObject(in: element, normalizedKeys: normalizedKeys) {
                    return nested
                }
            }
            return nil
        default:
            return nil
        }
    }

    static func firstJSONString(in value: Any, keys: [String]) -> String? {
        let normalized = Set(keys.map { normalizeApprovalKey($0) })
        return firstJSONString(in: value, normalizedKeys: normalized)
    }

    static func firstJSONString(in value: Any, normalizedKeys: Set<String>) -> String? {
        switch value {
        case let dictionary as [String: Any]:
            for (key, child) in dictionary {
                guard normalizedKeys.contains(normalizeApprovalKey(key)) else { continue }
                if let string = child as? String, !string.isEmpty {
                    return string
                }
                if let json = encodeJSONObjectString(child) {
                    return json
                }
            }
            for child in dictionary.values {
                if let nested = firstJSONString(in: child, normalizedKeys: normalizedKeys) {
                    return nested
                }
            }
            return nil
        case let array as [Any]:
            for element in array {
                if let nested = firstJSONString(in: element, normalizedKeys: normalizedKeys) {
                    return nested
                }
            }
            return nil
        default:
            return nil
        }
    }

    static func encodeJSONObjectString(_ value: Any) -> String? {
        JSONDictionaryHelpers.prettyJSONString(from: value, sortedKeys: false)
    }

    static func normalizeApprovalKey(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
    }

    static func parseResponseUsage(from params: [String: Any]) -> ResponseUsage? {
        func count(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  // CodexJSONValue uses Double; beyond its safe integer range the wire count
                  // may already have rounded before normalization. Do not claim exact usage.
                  number.doubleValue < 9_007_199_254_740_992,
                  let integer = Int(number.stringValue), integer >= 0
            else { return nil }
            return integer
        }
        guard let usage = params["usage"] as? [String: Any],
              let input = count(usage["inputTokens"]),
              let output = count(usage["outputTokens"])
        else { return nil }
        return ResponseUsage(inputTokens: input, outputTokens: output)
    }

    func parseTokenUsage(from params: [String: Any]) -> AgentContextUsage? {
        Self.parseTokenUsagePayload(from: params)
    }

    static func parseTokenUsagePayload(from params: [String: Any]) -> AgentContextUsage? {
        let tokenUsage = tokenUsageObject(from: params)
        guard let tokenUsage else { return nil }

        let last = usageBreakdown(
            in: tokenUsage,
            keys: ["last", "lastTokenUsage", "last_token_usage"]
        )
        let total = usageBreakdown(
            in: tokenUsage,
            keys: ["total", "totalTokenUsage", "total_token_usage"]
        )
        let lastTotal = usageTotalTokens(from: last)
        let totalTotal = usageTotalTokens(from: total)
        let contextWindow =
            intValue(tokenUsage["modelContextWindow"])
                ?? intValue(tokenUsage["model_context_window"])
                ?? intValue(tokenUsage["contextWindow"])
                ?? intValue(tokenUsage["context_window"])

        guard contextWindow != nil || lastTotal != nil || totalTotal != nil else {
            return nil
        }
        return AgentContextUsage(
            modelContextWindow: contextWindow,
            lastTotalTokens: lastTotal,
            totalTotalTokens: totalTotal
        )
    }

    static func tokenUsageObject(from params: [String: Any]) -> [String: Any]? {
        if let tokenUsage = params["tokenUsage"] as? [String: Any] {
            return tokenUsage
        }
        if let tokenUsage = params["token_usage"] as? [String: Any] {
            return tokenUsage
        }
        let hasTokenUsageShape =
            params["last"] != nil
                || params["total"] != nil
                || params["lastTokenUsage"] != nil
                || params["last_token_usage"] != nil
                || params["totalTokenUsage"] != nil
                || params["total_token_usage"] != nil
                || params["modelContextWindow"] != nil
                || params["model_context_window"] != nil
        return hasTokenUsageShape ? params : nil
    }

    static func usageBreakdown(
        in tokenUsage: [String: Any],
        keys: [String]
    ) -> [String: Any]? {
        for key in keys {
            if let value = tokenUsage[key] as? [String: Any] {
                return value
            }
        }
        return nil
    }

    static func usageTotalTokens(from usage: [String: Any]?) -> Int? {
        guard let usage else { return nil }

        if let explicit =
            intValue(usage["totalTokens"])
                ?? intValue(usage["total_tokens"])
                ?? intValue(usage["tokenCount"])
                ?? intValue(usage["token_count"])
        {
            return explicit
        }

        let input = intValue(usage["inputTokens"]) ?? intValue(usage["input_tokens"])
        let cachedInput = intValue(usage["cachedInputTokens"]) ?? intValue(usage["cached_input_tokens"])
        let output = intValue(usage["outputTokens"]) ?? intValue(usage["output_tokens"])
        let reasoningOutput =
            intValue(usage["reasoningOutputTokens"])
                ?? intValue(usage["reasoning_output_tokens"])

        if input == nil, cachedInput == nil, output == nil, reasoningOutput == nil {
            return nil
        }
        return (input ?? 0) + (cachedInput ?? 0) + (output ?? 0) + (reasoningOutput ?? 0)
    }

    func decodeParams(_ params: [String: CodexJSONValue]) -> [String: Any] {
        var output: [String: Any] = [:]
        for (key, value) in params {
            output[key] = value.toAny()
        }
        return output
    }

    func makeReasoningGroupID(kind: String, itemID: String?, index: Int?) -> String? {
        guard let itemID else { return nil }
        if let index {
            return "\(kind):\(itemID):\(index)"
        }
        return "\(kind):\(itemID)"
    }

    func intValue(_ value: Any?) -> Int? {
        Self.intValue(value)
    }

    static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as Int:
            return number
        case let number as Int64:
            return Int(number)
        case let number as UInt:
            return Int(number)
        case let number as UInt64:
            return Int(number)
        case let number as Double:
            return intValueFromFloatingPoint(number)
        case let number as Float:
            return intValueFromFloatingPoint(Double(number))
        case let number as NSNumber:
            return number.intValue
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let asInt = Int(trimmed) {
                return asInt
            }
            if let asDouble = Double(trimmed) {
                return intValueFromFloatingPoint(asDouble)
            }
            return nil
        default:
            return nil
        }
    }

    static func intValueFromFloatingPoint(_ value: Double) -> Int? {
        guard value.isFinite else { return nil }
        guard value >= Double(Int.min), value <= Double(Int.max) else { return nil }
        return Int(value)
    }

    static func int64Value(_ value: Any?) -> Int64? {
        switch value {
        case let number as Int:
            return Int64(number)
        case let number as Int64:
            return number
        case let number as UInt:
            guard number <= UInt(Int64.max) else { return nil }
            return Int64(number)
        case let number as UInt64:
            guard number <= UInt64(Int64.max) else { return nil }
            return Int64(number)
        case let number as Double:
            return int64ValueFromFloatingPoint(number)
        case let number as Float:
            return int64ValueFromFloatingPoint(Double(number))
        case let number as NSNumber:
            return number.int64Value
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let asInt64 = Int64(trimmed) {
                return asInt64
            }
            if let asDouble = Double(trimmed) {
                return int64ValueFromFloatingPoint(asDouble)
            }
            return nil
        default:
            return nil
        }
    }

    static func int64ValueFromFloatingPoint(_ value: Double) -> Int64? {
        guard value.isFinite else { return nil }
        guard value >= Double(Int64.min), value <= Double(Int64.max) else { return nil }
        return Int64(value)
    }

    func mapTurnStatus(_ raw: String) -> TurnStatus {
        switch raw.lowercased() {
        case "completed":
            .completed
        case "interrupted":
            .interrupted
        case "failed":
            .failed
        default:
            .completed
        }
    }
}
