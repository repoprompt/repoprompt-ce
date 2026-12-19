import Foundation
import OSLog
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptProcess

final class CodexCLIProvider: AIProvider {
    private struct StreamAttemptFailure: Error {
        let underlying: Error
        let emittedOutput: Bool
    }

    /// Codex's app server only accepts image file paths, so request-scoped images are staged.
    private static func stageImages(_ planned: [PlannedAttachment]) async throws -> OracleTransientImageStaging? {
        do {
            return try await OracleTransientImageStaging.stage(planned, route: .codexAppServer)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AIProviderError.invalidConfiguration(
                detail: "Codex could not securely stage Oracle image input in temporary storage."
            )
        }
    }

    private static func attachments(for staging: OracleTransientImageStaging?) -> [AgentFileAttachment] {
        staging?.files.map { AgentFileAttachment(source: .localFile(path: $0.path), title: $0.title) } ?? []
    }

    private struct ReconciledTerminalTurn: Equatable {
        let turnID: String
        let status: CodexNativeSessionController.TurnStatus
        let failure: CodexNativeSessionController.TurnFailure?
    }

    private actor TerminalReconciliationState {
        private var lastEventAt: TimeInterval
        private var eventGeneration: UInt64 = 0
        private var terminalCandidateObserved = false
        private var reconciledTerminal: ReconciledTerminalTurn?

        init(startedAt: TimeInterval) {
            lastEventAt = startedAt
        }

        func recordEvent(at timestamp: TimeInterval) {
            lastEventAt = timestamp
            eventGeneration &+= 1
        }

        func markTerminalCandidate() {
            terminalCandidateObserved = true
        }

        func probeGeneration(
            at timestamp: TimeInterval,
            after inactivityInterval: TimeInterval
        ) -> UInt64? {
            guard terminalCandidateObserved,
                  reconciledTerminal == nil,
                  timestamp - lastEventAt >= inactivityInterval
            else {
                return nil
            }
            return eventGeneration
        }

        func claim(
            _ terminal: ReconciledTerminalTurn,
            ifEventGenerationIs expectedGeneration: UInt64
        ) -> Bool {
            guard reconciledTerminal == nil,
                  eventGeneration == expectedGeneration
            else {
                return false
            }
            reconciledTerminal = terminal
            return true
        }

        func terminal() -> ReconciledTerminalTurn? {
            reconciledTerminal
        }
    }

    private actor TurnTimeoutState {
        private var didTimeout = false

        func markTimedOut() {
            didTimeout = true
        }

        func isTimedOut() -> Bool {
            didTimeout
        }
    }

    private struct TurnTimeoutMonitor {
        let state: TurnTimeoutState
        let task: Task<Void, Never>
    }

    /// Owns the transport and the fresh thread for a single provider attempt.
    actor RequestAppServer {
        private static let logger = Logger(subsystem: "com.repoprompt.agents", category: "CodexCLIProvider")

        let client: CodexAppServerClient
        private var temporaryConversationID: String?
        private var threadRetirement: Task<Void, Never>?

        init(client: CodexAppServerClient) {
            self.client = client
        }

        /// Bind before submitting the first turn, which is what persists the rollout.
        /// A stop that wins this race closes a still-unmaterialized thread.
        func associateTemporaryConversation(_ id: String) throws {
            guard threadRetirement == nil else { throw CancellationError() }
            guard temporaryConversationID == nil else {
                throw AIProviderError.invalidResponse(detail: "The one-shot Codex request already owns a conversation.")
            }
            temporaryConversationID = id
        }

        func stop() async {
            if threadRetirement == nil {
                let conversationID = temporaryConversationID
                let client = client
                // Cancellation of a consumer must not prevent the owned server from
                // settling its temporary thread before the request closes the transport.
                threadRetirement = Task {
                    guard let conversationID else { return }
                    let handle = ProviderConversationCleanupHandle(
                        provider: String(describing: AIProviderType.codex),
                        conversationID: conversationID
                    )
                    let cleanup = CodexConversationCleanupService(
                        requestExecutor: { method, params, timeout in
                            try await client.request(method: method, params: params, timeout: timeout)
                        },
                        timeout: 3
                    )
                    let outcome = await cleanup.cleanup(handle, action: .delete)
                    if case .succeeded = outcome { return }
                    Self.logger.warning("Codex temporary conversation cleanup failed: \(outcome.message ?? "Unknown error", privacy: .private)")
                }
            }
            await threadRetirement?.value
            await client.stop()
        }
    }

    private let workingDirectory: String?
    private let launchSnapshot: CodexRuntimeAuthority.LaunchSnapshot
    private let enableDebugLogging: Bool
    private let defaultRequestTimeout: TimeInterval
    private let testRequestTimeout: TimeInterval
    private let terminalSnapshotReconciliationInterval: TimeInterval
    private let maxRetries: Int
    private let appServerReadyHook: (() async throws -> Void)?
    private let sessionControllerFactory: ((Set<String>, TimeInterval) -> CodexSessionControlling)?
    private let authRecovery: any CodexManagedAuthRecovering
    private let perfRecorder: any AgentModePerfRecording
    private let initialBackoff: TimeInterval = 1.0
    private let maxBackoff: TimeInterval = 8.0
    private let reminderBlock = """
    <codex reminder>You are operating in text only mode. No tool calls are permitted, as they will result in task failure. You must carefully read the system prompt, attached files and user message, and format your response as specified. Think carefully through your response and then answer comprehensively to address the user's task, specified in <user_instructions>.</codex reminder>
    """

    private let activeStreamTasksLock = NSLock()
    private var activeStreamTasks: [UUID: Task<Void, Never>] = [:]
    private let activeRequestClientsLock = NSLock()
    private var activeRequestClients: [UUID: RequestAppServer] = [:]

    init(
        workingDirectory: String? = nil,
        launchSnapshot: CodexRuntimeAuthority.LaunchSnapshot = CodexRuntimeAuthority.currentLaunchSnapshot(),
        enableDebugLogging: Bool = false,
        defaultRequestTimeout: TimeInterval? = nil,
        testRequestTimeout: TimeInterval? = nil,
        terminalSnapshotReconciliationInterval: TimeInterval = 5,
        maxRetries: Int? = nil,
        logCollector: CLIProcessLogCollector? = nil,
        appServerReadyHook: (() async throws -> Void)? = nil,
        authRecovery: any CodexManagedAuthRecovering = CodexManagedAuthRecoveryService.shared,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder(),
        sessionControllerFactory: ((Set<String>, TimeInterval) -> CodexSessionControlling)? = nil
    ) {
        self.workingDirectory = workingDirectory
        self.launchSnapshot = launchSnapshot
        self.enableDebugLogging = enableDebugLogging
        self.defaultRequestTimeout = defaultRequestTimeout ?? (45 * 60)
        self.testRequestTimeout = testRequestTimeout ?? 30
        self.terminalSnapshotReconciliationInterval = max(
            0.01,
            terminalSnapshotReconciliationInterval
        )
        self.maxRetries = maxRetries ?? 2
        self.appServerReadyHook = appServerReadyHook
        self.authRecovery = authRecovery
        self.perfRecorder = perfRecorder
        self.sessionControllerFactory = sessionControllerFactory
        _ = logCollector

        // Ensure RepoPrompt MCP server entry exists before building overrides.
        _ = MCPIntegrationHelper.ensureCodexServerForDiscovery(launchSnapshot: launchSnapshot)
    }

    func streamMessage(_ aiMessage: AIMessage, model: AIModel, maxTokens _: Int? = nil) async throws -> AsyncThrowingStream<AIStreamResult, Error> {
        let baseInstructions = buildBaseInstructions(from: aiMessage)
        let planned = try AttachmentEncoding.plan(aiMessage.attachments, route: .codexAppServer)
        let prompt = promptAppendingAttachmentTitles(buildPrompt(from: aiMessage, planned: planned), planned: planned)
        let requestedModelIdentifier = modelIdentifier(for: model)
        let fallbackReasoningEffort = model.defaultReasoningEffort
        let serviceTier = model.codexServiceTier
        let contextWindowSelection = CodexContextWindowPreferences.selection()

        return AsyncThrowingStream { continuation in
            let streamID = UUID()
            let bridgeTask = Task { [weak self] in
                defer {
                    self?.unregisterActiveStreamTask(streamID)
                    self?.unregisterActiveRequestClient(streamID)
                }
                guard let self else {
                    continuation.finish(throwing: AIProviderError.invalidConfiguration(detail: "Codex provider was released before streaming started."))
                    return
                }

                do {
                    let imageStaging = try await Self.stageImages(planned)
                    defer { imageStaging?.cleanup() }
                    try await streamViaAppServer(
                        baseInstructions: baseInstructions,
                        prompt: prompt,
                        attachments: Self.attachments(for: imageStaging),
                        requestedModelIdentifier: requestedModelIdentifier,
                        fallbackReasoningEffort: fallbackReasoningEffort,
                        serviceTier: serviceTier,
                        requestID: streamID,
                        contextWindowSelection: contextWindowSelection,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            registerActiveStreamTask(bridgeTask, id: streamID)
            continuation.onTermination = { @Sendable _ in
                bridgeTask.cancel()
            }
        }
    }

    func completeMessage(_ aiMessage: AIMessage, model: AIModel, maxTokens: Int? = nil) async throws -> AICompletionResult {
        let stream = try await streamMessage(aiMessage, model: model, maxTokens: maxTokens)
        var textParts: [String] = []
        var promptTokens: Int?
        var completionTokens: Int?
        var cost: Double?
        var sawMessageStop = false

        for try await result in stream {
            switch result.type {
            case "content":
                if let text = result.text, !text.isEmpty {
                    textParts.append(text)
                }
            case "message_stop":
                sawMessageStop = true
                if let value = result.promptTokens { promptTokens = value }
                if let value = result.completionTokens { completionTokens = value }
                if let value = result.cost { cost = value }
            case "error":
                throw AIProviderError.invalidConfiguration(detail: result.text ?? "Codex app-server reported an error")
            default:
                continue
            }
        }

        guard sawMessageStop || !textParts.isEmpty else {
            throw AIProviderError.invalidResponse(detail: "Codex app-server returned no completion")
        }

        return AICompletionResult(
            text: textParts.joined(),
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            cost: cost
        )
    }

    func dispose() async {
        cancelActiveStreamTasks()
        let activeClients = snapshotActiveRequestClients()
        for client in activeClients {
            await client.stop()
        }
    }

    func testConnection(timeout: TimeInterval? = nil) async throws -> Bool {
        let initialExcludeSet = await CodexBrokenServersCache.shared.getAll()
        let requestID = UUID()
        return try await testConnectionImpl(
            timeout: timeout,
            excludeServers: initialExcludeSet,
            requestID: requestID
        )
    }

    private func testConnectionImpl(
        timeout: TimeInterval?,
        excludeServers: Set<String>,
        requestID: UUID
    ) async throws -> Bool {
        try await testConnectionWithDefaultModel(
            timeout: timeout,
            excludeServers: excludeServers,
            requestID: requestID
        )
    }

    private func testConnectionWithDefaultModel(
        timeout: TimeInterval?,
        excludeServers: Set<String>,
        requestID: UUID
    ) async throws -> Bool {
        let aiMessage = AIMessage(systemPrompt: "", userMessage: "Reply with OK only")
        let baseInstructions = buildBaseInstructions(from: aiMessage)
        let prompt = buildPrompt(from: aiMessage)
        let appliedTimeout = timeout ?? testRequestTimeout
        var currentExcludeServers = excludeServers
        var didRetryBrokenServer = false
        var didRetryManagedAuthRecovery = false
        let contextWindowSelection = CodexContextWindowPreferences.selection()

        while true {
            do {
                let text = try await withActiveRequestAppServer(id: requestID) { requestServer in
                    try await runTurnCollectingText(
                        baseInstructions: baseInstructions,
                        prompt: prompt,
                        requestedModelIdentifier: nil,
                        fallbackReasoningEffort: nil,
                        excludeServers: currentExcludeServers,
                        requestServer: requestServer,
                        requestTimeout: appliedTimeout,
                        contextWindowSelection: contextWindowSelection
                    )
                }
                return text.lowercased().contains("ok")
            } catch {
                let detail = appServerErrorDetail(from: error)
                if !didRetryManagedAuthRecovery,
                   CodexManagedAuthRecoveryClassifier.isRecoverable(message: detail)
                {
                    didRetryManagedAuthRecovery = true
                    switch await authRecovery.refreshManagedAccount() {
                    case .recovered:
                        continue
                    case let .requiresUserLogin(message), let .temporarilyUnavailable(message):
                        throw AIProviderError.invalidConfiguration(detail: message)
                    case let .executableUnavailable(message):
                        throw AIProviderError.invalidConfiguration(detail: message)
                    }
                }
                if !didRetryBrokenServer,
                   let brokenServer = CodexProviderHelpers.extractBrokenServerName(from: detail),
                   !currentExcludeServers.contains(brokenServer)
                {
                    let isRepoPrompt = brokenServer.compare(MCPIntegrationHelper.repoPromptMCPServerName, options: .caseInsensitive) == .orderedSame
                    if !isRepoPrompt {
                        await CodexBrokenServersCache.shared.add(brokenServer)
                        currentExcludeServers.insert(brokenServer)
                    }
                    didRetryBrokenServer = true
                    continue
                }

                throw mapAppServerFailure(error: error, detail: detail, timeoutValue: appliedTimeout)
            }
        }
    }

    private func streamViaAppServer(
        baseInstructions: String,
        prompt: String,
        attachments: [AgentFileAttachment],
        requestedModelIdentifier: String?,
        fallbackReasoningEffort: String?,
        serviceTier: String?,
        requestID: UUID,
        contextWindowSelection: CodexContextWindowPreferences.Selection,
        continuation: AsyncThrowingStream<AIStreamResult, Error>.Continuation
    ) async throws {
        var attempt = 0
        var delay = initialBackoff
        var activeModelIdentifier = requestedModelIdentifier
        var didRetryBrokenServer = false
        var didRetryModelFallback = false
        var didRetryManagedAuthRecovery = false
        let maxAttempts = maxRetries + 3

        while attempt < maxAttempts {
            try Task.checkCancellation()
            attempt += 1
            let brokenServers = await CodexBrokenServersCache.shared.getAll()

            do {
                try await withActiveRequestAppServer(id: requestID) { requestServer in
                    try await runSingleStreamAttempt(
                        baseInstructions: baseInstructions,
                        prompt: prompt,
                        attachments: attachments,
                        requestedModelIdentifier: activeModelIdentifier,
                        fallbackReasoningEffort: fallbackReasoningEffort,
                        serviceTier: serviceTier,
                        excludeServers: brokenServers,
                        requestServer: requestServer,
                        requestTimeout: defaultRequestTimeout,
                        contextWindowSelection: contextWindowSelection,
                        continuation: continuation
                    )
                }
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as StreamAttemptFailure {
                let detail = appServerErrorDetail(from: failure.underlying)

                if failure.emittedOutput,
                   CodexManagedAuthRecoveryClassifier.isRecoverable(message: detail)
                {
                    throw AIProviderError.invalidConfiguration(detail: CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage)
                }

                if !failure.emittedOutput {
                    if !didRetryManagedAuthRecovery,
                       CodexManagedAuthRecoveryClassifier.isRecoverable(message: detail)
                    {
                        didRetryManagedAuthRecovery = true
                        switch await authRecovery.refreshManagedAccount() {
                        case .recovered:
                            continue
                        case let .requiresUserLogin(message), let .temporarilyUnavailable(message):
                            throw AIProviderError.invalidConfiguration(detail: message)
                        case let .executableUnavailable(message):
                            throw AIProviderError.invalidConfiguration(detail: message)
                        }
                    }

                    if !didRetryBrokenServer,
                       let brokenServer = CodexProviderHelpers.extractBrokenServerName(from: detail)
                    {
                        let isRepoPrompt = brokenServer.compare(MCPIntegrationHelper.repoPromptMCPServerName, options: .caseInsensitive) == .orderedSame
                        if !isRepoPrompt {
                            await CodexBrokenServersCache.shared.add(brokenServer)
                        }
                        didRetryBrokenServer = true
                        continue
                    }

                    if !didRetryModelFallback,
                       let fallbackModel = CodexProviderHelpers.codexFallbackModelIfNeeded(
                           attemptedModel: activeModelIdentifier,
                           errorDetail: detail
                       )
                    {
                        activeModelIdentifier = fallbackModel
                        didRetryModelFallback = true
                        continue
                    }

                    if attempt <= maxRetries,
                       shouldRetry(detail: detail, timedOut: isTimeoutDetail(detail))
                    {
                        let jitter = Double.random(in: 0.8 ... 1.2)
                        let sleepSeconds = min(delay, maxBackoff) * jitter
                        try await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000))
                        delay = min(delay * 2, maxBackoff)
                        continue
                    }
                }

                throw mapAppServerFailure(error: failure.underlying, detail: detail, timeoutValue: defaultRequestTimeout)
            } catch {
                let detail = appServerErrorDetail(from: error)
                if !didRetryManagedAuthRecovery,
                   CodexManagedAuthRecoveryClassifier.isRecoverable(message: detail)
                {
                    didRetryManagedAuthRecovery = true
                    switch await authRecovery.refreshManagedAccount() {
                    case .recovered:
                        continue
                    case let .requiresUserLogin(message), let .temporarilyUnavailable(message):
                        throw AIProviderError.invalidConfiguration(detail: message)
                    case let .executableUnavailable(message):
                        throw AIProviderError.invalidConfiguration(detail: message)
                    }
                }
                throw mapAppServerFailure(error: error, detail: detail, timeoutValue: defaultRequestTimeout)
            }
        }

        throw AIProviderError.invalidConfiguration(detail: "Codex app-server exhausted retry attempts.")
    }

    private func runSingleStreamAttempt(
        baseInstructions: String,
        prompt: String,
        attachments: [AgentFileAttachment],
        requestedModelIdentifier: String?,
        fallbackReasoningEffort: String?,
        serviceTier: String?,
        excludeServers: Set<String>,
        requestServer: RequestAppServer?,
        requestTimeout: TimeInterval,
        contextWindowSelection: CodexContextWindowPreferences.Selection,
        continuation: AsyncThrowingStream<AIStreamResult, Error>.Continuation
    ) async throws {
        let appServerClient = requestServer?.client
        let selection = appServerSelection(
            requestedModelIdentifier: requestedModelIdentifier,
            fallbackReasoningEffort: fallbackReasoningEffort,
            serviceTier: serviceTier
        )
        let controller = makeInteractiveSessionController(
            appServerClient: appServerClient,
            excludeServers: excludeServers,
            requestTimeout: requestTimeout,
            contextWindowSelection: contextWindowSelection
        )

        var responseUsageByID: [String: CodexNativeSessionController.ResponseUsage] = [:]
        var exactUsage: CodexNativeSessionController.ResponseUsage?
        var usageUnavailable = false
        var emittedOutput = false
        var canonicalAssistantTextByScope: [CodexNativeSessionController.ItemScope: String] = [:]
        let timeoutMonitor = startTurnTimeoutMonitor(timeout: requestTimeout, controller: controller)
        defer {
            timeoutMonitor?.task.cancel()
        }

        do {
            try await withTaskCancellationHandler(operation: {
                try await prepareAppServerClient(
                    appServerClient: appServerClient,
                    requestTimeout: requestTimeout
                )
                let sessionRef = try await controller.startOrResume(
                    existing: nil,
                    baseInstructions: baseInstructions,
                    model: selection.model,
                    reasoningEffort: selection.reasoningEffort,
                    serviceTier: selection.serviceTier
                )
                try await requestServer?.associateTemporaryConversation(sessionRef.conversationID)
                let turnReceipt = try await controller.startUserTurn(
                    text: prompt,
                    attachments: attachments,
                    model: selection.model,
                    reasoningEffort: selection.reasoningEffort,
                    serviceTier: selection.serviceTier
                )

                let cleanupSessionRef = requestServer == nil ? sessionRef : nil
                var sawCompletion = false
                let reconciliationState = TerminalReconciliationState(
                    startedAt: ProcessInfo.processInfo.systemUptime
                )
                let reconciliationMonitor = startTerminalSnapshotReconciliationMonitor(
                    expectedTurnID: turnReceipt.provisionalSubmissionID,
                    requestTimeout: requestTimeout,
                    controller: controller,
                    state: reconciliationState
                )
                defer {
                    reconciliationMonitor.cancel()
                }
                eventLoop: for await event in controller.events {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    await reconciliationState.recordEvent(
                        at: ProcessInfo.processInfo.systemUptime
                    )

                    switch event {
                    case let .assistantDelta(delta):
                        guard !delta.isEmpty else { continue }
                        emittedOutput = true
                        continuation.yield(AIStreamResult(type: "content", text: delta))

                    case let .canonicalAssistantDelta(text, scope):
                        guard !text.isEmpty else { continue }
                        canonicalAssistantTextByScope[scope, default: ""] += text
                        emittedOutput = true
                        continuation.yield(AIStreamResult(type: "content", text: text))

                    case let .assistantCompleted(payload):
                        await reconciliationState.markTerminalCandidate()
                        let existing = canonicalAssistantTextByScope[payload.scope] ?? ""
                        let existingUTF8 = existing.utf8
                        let completedUTF8 = payload.text.utf8
                        if existing.isEmpty {
                            if !payload.text.isEmpty {
                                emittedOutput = true
                                continuation.yield(AIStreamResult(type: "content", text: payload.text))
                            }
                        } else if completedUTF8.starts(with: existingUTF8),
                                  !completedUTF8.elementsEqual(existingUTF8)
                        {
                            let suffix = String(decoding: completedUTF8.dropFirst(existingUTF8.count), as: UTF8.self)
                            if !suffix.isEmpty {
                                emittedOutput = true
                                continuation.yield(AIStreamResult(type: "content", text: suffix))
                            }
                        }
                        canonicalAssistantTextByScope[payload.scope] = payload.text

                    case let .responseUsage(threadID, turnID, responseID, usage):
                        guard threadID == sessionRef.conversationID,
                              turnID == turnReceipt.provisionalSubmissionID,
                              !usageUnavailable
                        else { continue }
                        guard let responseID, let usage else {
                            usageUnavailable = true
                            exactUsage = nil
                            continue
                        }
                        if let previous = responseUsageByID[responseID] {
                            if previous != usage {
                                usageUnavailable = true
                                exactUsage = nil
                            }
                            continue
                        }
                        let input = (exactUsage?.inputTokens ?? 0).addingReportingOverflow(usage.inputTokens)
                        let output = (exactUsage?.outputTokens ?? 0).addingReportingOverflow(usage.outputTokens)
                        guard !input.overflow, !output.overflow else {
                            usageUnavailable = true
                            exactUsage = nil
                            continue
                        }
                        responseUsageByID[responseID] = usage
                        exactUsage = .init(inputTokens: input.partialValue, outputTokens: output.partialValue)

                    case let .reasoningDelta(payload):
                        guard !payload.text.isEmpty else { continue }
                        emittedOutput = true
                        continuation.yield(AIStreamResult(type: "reasoning", text: nil, reasoning: payload.text))

                    case .turnCompleted(turnID: _, status: let status, failure: let failure):
                        switch status {
                        case .completed:
                            sawCompletion = true
                            continuation.yield(Self.messageStopEvent(sessionRef: cleanupSessionRef, usage: exactUsage))
                            break eventLoop
                        case .interrupted:
                            throw CancellationError()
                        case .failed:
                            throw AIProviderError.invalidResponse(
                                detail: failure?.message ?? "Codex app-server turn failed."
                            )
                        }

                    case .contextCompacted(turnID: _):
                        continue

                    case .livenessActivity:
                        continue

                    case let .errorNotification(notification):
                        let willRetry = notification.willRetry
                            ?? Self.isRetriableStreamErrorMessage(notification.message)
                        if willRetry {
                            continuation.yield(AIStreamResult(type: "status", text: notification.message))
                            continue
                        }
                        throw AIProviderError.invalidConfiguration(detail: notification.message)

                    case let .error(message):
                        if Self.isRetriableStreamErrorMessage(message) {
                            continuation.yield(AIStreamResult(type: "status", text: message))
                            continue
                        }
                        throw AIProviderError.invalidConfiguration(detail: message)

                    case let .serverRequestIssue(issue):
                        throw AIProviderError.invalidConfiguration(detail: issue.message)

                    case .requestUserInput:
                        await controller.cancelCurrentTurn()
                        throw AIProviderError.invalidConfiguration(detail: "Codex request_user_input prompts require Agent Mode UI. Retry this action in Agent Mode.")

                    case .mcpElicitationRequest:
                        await controller.cancelCurrentTurn()
                        throw AIProviderError.invalidConfiguration(detail: "Codex MCP elicitation prompts require Agent Mode UI. Retry this action in Agent Mode.")

                    case .approvalRequest:
                        throw AIProviderError.invalidConfiguration(detail: "Codex app-server requested tool approval while interactive chat tools are disabled.")

                    case .permissionsRequest:
                        await controller.cancelCurrentTurn()
                        throw AIProviderError.invalidConfiguration(detail: "Codex app-server requested permissions approval while interactive chat tools are disabled.")

                    case .toolCall, .toolResult, .commandExecutionRunning:
                        throw AIProviderError.invalidConfiguration(detail: "Codex app-server emitted tool events while interactive chat tools are disabled.")

                    case .reasoningCompleted, .tokenUsage, .turnStarted(turnID: _), .system:
                        continue
                    }
                }

                if !sawCompletion,
                   let reconciledTerminal = await reconciliationState.terminal()
                {
                    switch reconciledTerminal.status {
                    case .completed:
                        sawCompletion = true
                        // A terminal snapshot proves text completion, not exhaustive raw-response delivery.
                        // Even the final response usage may arrive after its item/completed notification.
                        continuation.yield(Self.messageStopEvent(sessionRef: cleanupSessionRef))
                    case .interrupted:
                        throw CancellationError()
                    case .failed:
                        throw AIProviderError.invalidResponse(
                            detail: reconciledTerminal.failure?.message
                                ?? "Codex's persisted turn completed with a failure after its terminal notification was missed."
                        )
                    }
                }
                if !sawCompletion {
                    if await didTimeout(monitor: timeoutMonitor) {
                        throw timeoutError(for: requestTimeout)
                    }
                    throw AIProviderError.invalidResponse(detail: "Codex app-server stream ended before turn completion.")
                }
            }, onCancel: {
                Task {
                    await controller.cancelCurrentTurn()
                    await controller.shutdown()
                }
            })
            await controller.shutdown()
        } catch is CancellationError {
            await controller.cancelCurrentTurn()
            await controller.shutdown()
            throw CancellationError()
        } catch {
            await controller.shutdown()
            throw StreamAttemptFailure(underlying: error, emittedOutput: emittedOutput)
        }
    }

    private func runTurnCollectingText(
        baseInstructions: String,
        prompt: String,
        requestedModelIdentifier: String?,
        fallbackReasoningEffort: String?,
        serviceTier: String? = nil,
        excludeServers: Set<String>,
        requestServer: RequestAppServer?,
        requestTimeout: TimeInterval,
        contextWindowSelection: CodexContextWindowPreferences.Selection
    ) async throws -> String {
        let appServerClient = requestServer?.client
        let selection = appServerSelection(
            requestedModelIdentifier: requestedModelIdentifier,
            fallbackReasoningEffort: fallbackReasoningEffort,
            serviceTier: serviceTier
        )
        let controller = makeInteractiveSessionController(
            appServerClient: appServerClient,
            excludeServers: excludeServers,
            requestTimeout: requestTimeout,
            contextWindowSelection: contextWindowSelection
        )

        let timeoutMonitor = startTurnTimeoutMonitor(timeout: requestTimeout, controller: controller)
        defer {
            timeoutMonitor?.task.cancel()
        }

        do {
            let text = try await withTaskCancellationHandler(operation: {
                try await prepareAppServerClient(
                    appServerClient: appServerClient,
                    requestTimeout: requestTimeout
                )
                let sessionRef = try await controller.startOrResume(
                    existing: nil,
                    baseInstructions: baseInstructions,
                    model: selection.model,
                    reasoningEffort: selection.reasoningEffort,
                    serviceTier: selection.serviceTier
                )
                try await requestServer?.associateTemporaryConversation(sessionRef.conversationID)
                _ = try await controller.startUserTurn(
                    text: prompt,
                    attachments: [],
                    model: selection.model,
                    reasoningEffort: selection.reasoningEffort,
                    serviceTier: selection.serviceTier
                )

                var textParts: [String] = []
                var canonicalPartIndexByScope: [CodexNativeSessionController.ItemScope: Int] = [:]
                var sawCompletion = false
                eventLoop: for await event in controller.events {
                    if Task.isCancelled {
                        throw CancellationError()
                    }

                    switch event {
                    case let .assistantDelta(delta):
                        if !delta.isEmpty {
                            textParts.append(delta)
                        }

                    case let .canonicalAssistantDelta(text, scope):
                        guard !text.isEmpty else { continue }
                        if let index = canonicalPartIndexByScope[scope] {
                            textParts[index] += text
                        } else {
                            canonicalPartIndexByScope[scope] = textParts.count
                            textParts.append(text)
                        }

                    case let .assistantCompleted(payload):
                        if let index = canonicalPartIndexByScope[payload.scope] {
                            textParts[index] = payload.text
                        } else if !payload.text.isEmpty {
                            canonicalPartIndexByScope[payload.scope] = textParts.count
                            textParts.append(payload.text)
                        }

                    case .turnCompleted(turnID: _, status: let status, failure: let failure):
                        switch status {
                        case .completed:
                            sawCompletion = true
                            break eventLoop
                        case .interrupted:
                            throw CancellationError()
                        case .failed:
                            throw AIProviderError.invalidResponse(
                                detail: failure?.message ?? "Codex app-server turn failed."
                            )
                        }

                    case .contextCompacted(turnID: _):
                        continue

                    case .livenessActivity:
                        continue

                    case let .errorNotification(notification):
                        let willRetry = notification.willRetry
                            ?? Self.isRetriableStreamErrorMessage(notification.message)
                        if willRetry {
                            continue
                        }
                        throw AIProviderError.invalidConfiguration(detail: notification.message)

                    case let .error(message):
                        if Self.isRetriableStreamErrorMessage(message) {
                            continue
                        }
                        throw AIProviderError.invalidConfiguration(detail: message)

                    case let .serverRequestIssue(issue):
                        throw AIProviderError.invalidConfiguration(detail: issue.message)

                    case .requestUserInput:
                        await controller.cancelCurrentTurn()
                        throw AIProviderError.invalidConfiguration(detail: "Codex request_user_input prompts require Agent Mode UI. Retry this action in Agent Mode.")

                    case .mcpElicitationRequest:
                        await controller.cancelCurrentTurn()
                        throw AIProviderError.invalidConfiguration(detail: "Codex MCP elicitation prompts require Agent Mode UI. Retry this action in Agent Mode.")

                    case .approvalRequest:
                        throw AIProviderError.invalidConfiguration(detail: "Codex app-server requested tool approval while interactive chat tools are disabled.")

                    case .permissionsRequest:
                        await controller.cancelCurrentTurn()
                        throw AIProviderError.invalidConfiguration(detail: "Codex app-server requested permissions approval while interactive chat tools are disabled.")

                    case .toolCall, .toolResult, .commandExecutionRunning:
                        throw AIProviderError.invalidConfiguration(detail: "Codex app-server emitted tool events while interactive chat tools are disabled.")

                    case .responseUsage, .reasoningDelta, .reasoningCompleted, .tokenUsage, .turnStarted(turnID: _), .system:
                        continue
                    }
                }

                if !sawCompletion {
                    if await didTimeout(monitor: timeoutMonitor) {
                        throw timeoutError(for: requestTimeout)
                    }
                    throw AIProviderError.invalidResponse(detail: "Codex app-server stream ended before turn completion.")
                }
                return textParts.joined()
            }, onCancel: {
                Task {
                    await controller.cancelCurrentTurn()
                    await controller.shutdown()
                }
            })
            await controller.shutdown()
            return text
        } catch is CancellationError {
            await controller.cancelCurrentTurn()
            await controller.shutdown()
            throw CancellationError()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    private func prepareAppServerClient(
        appServerClient: CodexAppServerClient?,
        requestTimeout: TimeInterval
    ) async throws {
        if let appServerReadyHook {
            try await appServerReadyHook()
        }
        guard let appServerClient else { return }
        if enableDebugLogging {
            await appServerClient.updateConfig(
                CodexAppServerClient.Config(
                    commandName: "codex",
                    additionalPathHints: CLILaunchProfiles.codex.supplementalSearchPaths,
                    enableDebugLogging: true,
                    requestTimeout: nil
                )
            )
        }
        await appServerClient.updateDefaultRequestTimeout(requestTimeout)
        // The controller applies the non-Agent feature policy before it starts the process.
    }

    private func startTurnTimeoutMonitor(
        timeout: TimeInterval,
        controller: CodexSessionControlling
    ) -> TurnTimeoutMonitor? {
        guard timeout > 0 else { return nil }
        let state = TurnTimeoutState()
        let sleepNanos = UInt64(timeout * 1_000_000_000)
        let task = Task {
            do {
                try await Task.sleep(nanoseconds: sleepNanos)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await state.markTimedOut()
            await controller.shutdown()
        }
        return TurnTimeoutMonitor(state: state, task: task)
    }

    private func startTerminalSnapshotReconciliationMonitor(
        expectedTurnID: String,
        requestTimeout: TimeInterval,
        controller: CodexSessionControlling,
        state: TerminalReconciliationState
    ) -> Task<Void, Never> {
        let interval = terminalSnapshotReconciliationInterval
        let snapshotTimeout = min(5, max(0.1, requestTimeout))
        return Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(interval))
                    try Task.checkCancellation()
                    guard let eventGeneration = await state.probeGeneration(
                        at: ProcessInfo.processInfo.systemUptime,
                        after: interval
                    ) else {
                        continue
                    }
                    let snapshot = try await controller.readThreadSnapshot(
                        includeTurns: true,
                        timeout: snapshotTimeout
                    )
                    try Task.checkCancellation()
                    guard snapshot.latestTerminalTurnID == expectedTurnID,
                          snapshot.activeTurnIDs.isEmpty,
                          let status = snapshot.latestTurnStatus
                    else {
                        continue
                    }
                    let runtimeIsTerminal = snapshot.runtimeStatus == .idle
                        || (snapshot.runtimeStatus == .systemError && status == .failed)
                    guard runtimeIsTerminal else { continue }
                    let terminal = ReconciledTerminalTurn(
                        turnID: expectedTurnID,
                        status: status,
                        failure: snapshot.latestTurnFailure
                    )
                    guard await state.claim(
                        terminal,
                        ifEventGenerationIs: eventGeneration
                    ) else {
                        continue
                    }
                    await controller.shutdown()
                    return
                } catch is CancellationError {
                    return
                } catch {
                    continue
                }
            }
        }
    }

    private func didTimeout(monitor: TurnTimeoutMonitor?) async -> Bool {
        guard let monitor else { return false }
        return await monitor.state.isTimedOut()
    }

    private func timeoutError(for timeout: TimeInterval) -> AIProviderError {
        let seconds = Int(timeout)
        return AIProviderError.invalidConfiguration(detail: "Codex app-server timed out after \(seconds)s. Please try again shortly.")
    }

    func makeInteractiveSessionController(
        appServerClient: CodexAppServerClient?,
        excludeServers: Set<String>,
        requestTimeout: TimeInterval,
        contextWindowSelection: CodexContextWindowPreferences.Selection = .codexDefault
    ) -> CodexSessionControlling {
        if let sessionControllerFactory {
            return sessionControllerFactory(excludeServers, requestTimeout)
        }
        guard let appServerClient else {
            preconditionFailure("CodexCLIProvider requires an app-server client when no custom session controller factory is provided.")
        }

        let options = interactiveSessionOptions(
            excludeServers: excludeServers,
            requestTimeout: requestTimeout,
            contextWindowSelection: contextWindowSelection
        )

        return CodexNativeSessionController(
            client: appServerClient,
            runID: UUID(),
            tabID: UUID(),
            windowID: 0,
            workspacePaths: .uniform(workingDirectory),
            options: options,
            // The transport is owned by the outer request lifecycle, not by the
            // single-turn controller.
            clientShutdownBehavior: .none,
            perfRecorder: perfRecorder
        )
    }

    func makeRequestAppServerClient() -> CodexAppServerClient? {
        guard sessionControllerFactory == nil else { return nil }
        // Raw item mirrors can include original image bytes and exceed the transport frame limit.
        // Keep response-completed usage, but suppress the unused item mirror before server framing.
        return CodexProviderHelpers.makeOwnedNonAgentAppServerClient(
            launchSnapshot: launchSnapshot,
            optOutNotificationMethods: ["rawResponseItem/completed"]
        )
    }

    private func withActiveRequestAppServer<T>(
        id: UUID,
        operation: (RequestAppServer?) async throws -> T
    ) async throws -> T {
        let requestServer = makeRequestAppServerClient().map { RequestAppServer(client: $0) }
        if let requestServer {
            registerActiveRequestClient(requestServer, id: id)
        }
        defer {
            unregisterActiveRequestClient(id)
        }
        do {
            let result = try await operation(requestServer)
            await requestServer?.stop()
            return result
        } catch {
            await requestServer?.stop()
            throw error
        }
    }

    static func interactiveToolPolicy() -> CodexOverrides.ToolPolicy {
        CodexOverrides.ToolPolicy(
            toolOutputTokenLimit: MCPIntegrationHelper.desiredCodexToolOutputTokenLimit,
            shellToolEnabled: false,
            webSearchRequestEnabled: false,
            multiAgentEnabled: false
        )
    }

    func interactiveConfigOverrides(excludeServers: Set<String>, contextWindowSelection: CodexContextWindowPreferences.Selection = .codexDefault) -> [String: Any] {
        let serverEntries = MCPIntegrationHelper.codexMCPServerEntries()
        let toolPolicy = Self.interactiveToolPolicy()
        var overrides = CodexOverrides.appServerConfigMap(
            toolPolicy: toolPolicy,
            featurePolicy: .defaultDisabled
        )
        for (key, value) in CodexContextWindowPreferences.overrides(contextWindowSelection) {
            overrides[key] = value
        }
        let mcpOverrides = CodexOverrides.appServerMCPServerMap(
            entries: serverEntries,
            policy: .disableAll(exceptBroken: excludeServers)
        )
        for (key, value) in mcpOverrides {
            overrides[key] = value
        }
        return overrides
    }

    func interactiveSessionOptions(
        excludeServers: Set<String>,
        requestTimeout: TimeInterval,
        contextWindowSelection: CodexContextWindowPreferences.Selection = .codexDefault
    ) -> CodexNativeSessionController.Options {
        let configOverrides = interactiveConfigOverrides(excludeServers: excludeServers, contextWindowSelection: contextWindowSelection)
        return CodexNativeSessionController.Options(
            requestTimeout: requestTimeout,
            exactResponseUsageEnabled: true,
            host: AppCodexNativeSessionControllerHost(
                approvalPolicyProvider: { .never },
                sandboxModeProvider: { .readOnly },
                approvalReviewerProvider: { .user },
                goalSupportEnabledProvider: { false },
                reasoningSummariesEnabledProvider: { false },
                memoriesEnabledProvider: { false },
                computerUseEnabledProvider: { false }
            ),
            configOverridesProvider: { configOverrides },
            authTokensRefreshHandler: nil
        )
    }

    private func appServerSelection(
        requestedModelIdentifier: String?,
        fallbackReasoningEffort: String?,
        serviceTier: String? = nil
    ) -> (model: String?, reasoningEffort: String?, serviceTier: String?) {
        let specifier = CodexModelSpecifier(raw: requestedModelIdentifier)
        return (
            model: specifier.appServerModelParam,
            reasoningEffort: specifier.appServerEffortParam ?? fallbackReasoningEffort,
            serviceTier: specifier.appServerServiceTierParam ?? serviceTier
        )
    }

    private func buildBaseInstructions(from aiMessage: AIMessage) -> String {
        aiMessage.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func promptAppendingAttachmentTitles(_ prompt: String, planned: [PlannedAttachment]) -> String {
        let titles = planned.compactMap(\.titleAnnotation)
        guard !titles.isEmpty else { return prompt }
        return ([prompt] + titles).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private func buildPrompt(from aiMessage: AIMessage, planned: [PlannedAttachment] = []) -> String {
        let tail = aiMessage.buildTail(embedSystemPrompt: false)
        var conversation = ""
        let lastUserIndex = aiMessage.conversationMessages.lastIndex { $0.role == .user }
        for (index, message) in aiMessage.conversationMessages.enumerated() {
            var text = message.role == .user && index == lastUserIndex
                ? AttachmentEncoding.prependingInlineText(of: planned, to: message.content)
                : message.content
            if message.role == .user,
               index == lastUserIndex,
               !tail.isEmpty
            {
                text = tail + "\n\n" + text
            }
            let prefix = message.role == .user ? "User" : "Assistant"
            if !conversation.isEmpty {
                conversation += "\n\n"
            }
            conversation += "\(prefix): \(text)"
        }
        if aiMessage.conversationMessages.isEmpty, !tail.isEmpty {
            conversation = "User: \(tail)"
        }

        var sections: [String] = [reminderBlock]
        if !conversation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append(conversation)
        }
        return sections.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private func modelIdentifier(for model: AIModel) -> String? {
        switch model {
        case .codexCliGpt5Low,
             .codexCliGpt5Medium,
             .codexCliGpt5High,
             .codexCliGpt5XHigh,
             .codexCliGpt5Mini,
             .codexCliGpt5CodexLow,
             .codexCliGpt5CodexMedium,
             .codexCliGpt5CodexHigh,
             .codexCliGpt5CodexXHigh,
             .codexCliGpt5CodexMini:
            model.modelName
        default:
            model.providerType == .codex ? model.modelName : nil
        }
    }

    private static func isRetriableStreamErrorMessage(_ message: String) -> Bool {
        let normalized = message
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else { return false }
        return normalized.hasPrefix("reconnecting")
            || normalized.contains("reconnecting...")
            || normalized.contains("will retry")
            || normalized.contains("retrying")
    }

    private func shouldRetry(detail: String, timedOut: Bool) -> Bool {
        if timedOut { return true }
        let lower = detail.lowercased()
        if lower.contains("429") || lower.contains("rate limit") || lower.contains("too many requests") { return true }
        if lower.contains("overload") || lower.contains("overloaded") || lower.contains("busy") { return true }
        if lower.contains("502") || lower.contains("503") || lower.contains("504") || lower.contains("gateway") { return true }
        if lower.contains("timeout") || lower.contains("timed out") || lower.contains("context deadline exceeded") { return true }
        if lower.contains("econnreset") || lower.contains("connection reset") { return true }
        if lower.contains("network") || lower.contains("unreachable") { return true }
        return false
    }

    private func isTimeoutDetail(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        return lower.contains("timed out") || lower.contains("timeout")
    }

    private func mapAppServerFailure(error: Error, detail: String, timeoutValue: TimeInterval) -> Error {
        if let providerError = error as? AIProviderError {
            return providerError
        }

        let lower = detail.lowercased()
        if CodexProviderHelpers.isCodexExecutableUnavailableMessage(detail) {
            return AIProviderError.invalidConfiguration(detail: detail)
        }
        if isTimeoutDetail(detail) {
            return timeoutError(for: timeoutValue)
        }
        if lower.contains("unauthorized") || lower.contains("not authenticated") {
            return AIProviderError.invalidConfiguration(detail: CodexManagedAuthRecoveryClassifier.manualLoginGuidanceMessage)
        }
        if lower.contains("rate limit") || lower.contains("too many requests") || lower.contains("429") {
            return AIProviderError.invalidConfiguration(detail: "Codex CLI rate limited. Please wait a moment and try again.")
        }
        if lower.contains("overload") || lower.contains("overloaded") || lower.contains("busy") || lower.contains("503") {
            return AIProviderError.invalidConfiguration(detail: "Codex servers look overloaded. We attempted retries; please try again shortly.")
        }
        if detail.isEmpty {
            return AIProviderError.apiError(source: error)
        }
        return AIProviderError.apiError(
            source: NSError(
                domain: "CodexAppServer",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: detail]
            )
        )
    }

    private func appServerErrorDetail(from error: Error) -> String {
        if let providerError = error as? AIProviderError {
            switch providerError {
            case let .invalidConfiguration(detail):
                return detail
            case let .invalidResponse(detail):
                return detail
            case let .apiError(source):
                return source?.localizedDescription ?? error.localizedDescription
            default:
                break
            }
        }
        if let clientError = error as? CodexAppServerClient.ClientError {
            switch clientError {
            case let .requestFailed(failure):
                return failure.message
            case let .executableUnavailable(message):
                return message
            case let .transportWriteFailed(message, _):
                return message
            case let .transportReadSetupFailed(message, _):
                return message
            case .processNotRunning:
                return "Codex app-server process is not running."
            case .processExited, .stdoutFrameBudgetExceeded, .staleServerRequest:
                return clientError.localizedDescription
            case .invalidResponse:
                return "Codex app-server returned an invalid response."
            case .jsonDecodeFailed:
                return "Failed to decode Codex app-server JSON response."
            }
        }
        let localized = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !localized.isEmpty {
            return localized
        }
        return String(describing: error)
    }

    private static func messageStopEvent(
        sessionRef: CodexNativeSessionController.SessionRef? = nil,
        usage: CodexNativeSessionController.ResponseUsage? = nil
    ) -> AIStreamResult {
        let cleanupHandle = sessionRef.map {
            ProviderConversationCleanupHandle(
                provider: String(describing: AIProviderType.codex),
                conversationID: $0.conversationID,
                rolloutPath: $0.rolloutPath
            )
        }
        return AIStreamResult(
            type: "message_stop",
            text: nil,
            reasoning: nil,
            promptTokens: usage?.inputTokens,
            completionTokens: usage?.outputTokens,
            cost: nil,
            cleanupHandle: cleanupHandle
        )
    }

    private func registerActiveStreamTask(_ task: Task<Void, Never>, id: UUID) {
        activeStreamTasksLock.lock()
        activeStreamTasks[id] = task
        activeStreamTasksLock.unlock()
    }

    private func unregisterActiveStreamTask(_ id: UUID) {
        activeStreamTasksLock.lock()
        activeStreamTasks.removeValue(forKey: id)
        activeStreamTasksLock.unlock()
    }

    private func cancelActiveStreamTasks() {
        activeStreamTasksLock.lock()
        let tasks = Array(activeStreamTasks.values)
        activeStreamTasks.removeAll()
        activeStreamTasksLock.unlock()
        tasks.forEach { $0.cancel() }
    }

    private func registerActiveRequestClient(_ client: RequestAppServer, id: UUID) {
        activeRequestClientsLock.lock()
        activeRequestClients[id] = client
        activeRequestClientsLock.unlock()
    }

    private func unregisterActiveRequestClient(_ id: UUID) {
        activeRequestClientsLock.lock()
        activeRequestClients.removeValue(forKey: id)
        activeRequestClientsLock.unlock()
    }

    private func snapshotActiveRequestClients() -> [RequestAppServer] {
        activeRequestClientsLock.lock()
        let clients = Array(activeRequestClients.values)
        activeRequestClientsLock.unlock()
        return clients
    }
}
