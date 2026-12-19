import Foundation
import OSLog
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation

actor CodexInboundStreamTaskStartGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

final class CodexHookTrustRecoveryRace: @unchecked Sendable {
    enum Outcome {
        case succeeded
        case failed(Error)
        case deadline
    }

    private let lock = NSLock()
    private var outcome: Outcome?
    private var continuation: CheckedContinuation<Outcome, Never>?

    func wait() async -> Outcome {
        lock.lock()
        if let outcome {
            lock.unlock()
            return outcome
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            lock.unlock()
        }
    }

    func resolve(_ outcome: Outcome) {
        lock.lock()
        guard self.outcome == nil else {
            lock.unlock()
            return
        }
        self.outcome = outcome
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: outcome)
    }

    @discardableResult
    func resolveSucceeded(commit: () -> Void) -> Bool {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return false
        }
        commit()
        let resolved = Outcome.succeeded
        outcome = resolved
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: resolved)
        return true
    }
}

package struct CodexTurnStartReceipt: Equatable {
    package let provisionalSubmissionID: String

    package init(provisionalSubmissionID: String) {
        self.provisionalSubmissionID = provisionalSubmissionID
    }
}

package struct CodexTurnSteerReceipt: Equatable {
    package let acceptedTurnID: String

    package init(acceptedTurnID: String) {
        self.acceptedTurnID = acceptedTurnID
    }
}

package struct CodexTurnInterruptReceipt: Equatable {
    package let interruptedTurnID: String

    package init(interruptedTurnID: String) {
        self.interruptedTurnID = interruptedTurnID
    }
}

package enum CodexTurnSteerError: Error, LocalizedError, Equatable {
    case noActiveTurn(CodexAppServerClient.RequestFailure)
    case expectedTurnMismatch(
        expectedTurnID: String,
        actualTurnID: String?,
        failure: CodexAppServerClient.RequestFailure
    )
    case activeTurnNotSteerable(
        turnKind: String?,
        failure: CodexAppServerClient.RequestFailure
    )

    /// When returned by `steerUserTurn`, these cases are rejected RPCs, not ambiguous transport failures.
    package var definitivelyRejectsInput: Bool {
        switch self {
        case .noActiveTurn, .expectedTurnMismatch, .activeTurnNotSteerable: true
        }
    }

    package var errorDescription: String? {
        switch self {
        case let .noActiveTurn(failure):
            failure.message
        case let .expectedTurnMismatch(_, _, failure):
            failure.message
        case let .activeTurnNotSteerable(_, failure):
            failure.message
        }
    }
}

package enum CodexTurnInterruptError: Error, LocalizedError, Equatable {
    case reconciliationFailed(expectedTurnID: String, authoritativeTurnID: String?)
    case noUniqueActiveTurn(authoritativeTurnID: String?, observedTurnIDs: [String])

    package var errorDescription: String? {
        switch self {
        case let .reconciliationFailed(expectedTurnID, authoritativeTurnID):
            "Codex interrupt identity reconciliation failed: expected \(expectedTurnID), authoritative \(authoritativeTurnID ?? "nil")."
        case let .noUniqueActiveTurn(authoritativeTurnID, observedTurnIDs):
            "Codex interrupt identity reconciliation failed: authoritative \(authoritativeTurnID ?? "nil"), observed active turns \(observedTurnIDs)."
        }
    }
}

package protocol CodexSessionControlling: AgentCodexControllerHandle {
    var hasActiveThread: Bool { get }
    var currentSessionReference: CodexNativeSessionController.SessionRef? { get }
    func routingProcessID() async -> pid_t?
    var events: AsyncStream<CodexNativeSessionController.Event> { get }

    func ensureEventsStreamReady()
    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String
    ) async throws -> CodexNativeSessionController.SessionRef
    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?
    ) async throws -> CodexNativeSessionController.SessionRef
    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexNativeSessionController.SessionRef
    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        developerInstructions: String?,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexNativeSessionController.SessionRef
    func readThreadSnapshot(
        includeTurns: Bool,
        timeout: TimeInterval?
    ) async throws -> CodexNativeSessionController.ThreadSnapshot
    func readNativeToolProbeSnapshot(
        expectedTurnID: String,
        timeout: TimeInterval?
    ) async throws -> CodexNativeSessionController.ThreadSnapshot
    func outstandingBlockingNativeToolCallNames() async -> [String]
    func setThreadName(_ name: String, threadID: String?) async throws
    /// Complete permission-store I/O before the caller proves and releases provider input.
    func prepareUserTurnPermissions() async
    /// The alternate-style write must requalify released input on the caller's actor. A nil
    /// replacement keeps unprotected input unchanged; throwing cancels the second write.
    func startUserTurnWithPreparedPermissions(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?,
        isolation: isolated (any Actor)?,
        retryText: () throws -> String?
    ) async throws -> CodexTurnStartReceipt
    func startUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexTurnStartReceipt
    func steerUserTurn(
        text: String,
        attachments: [AgentFileAttachment],
        expectedTurnID: String
    ) async throws -> CodexTurnSteerReceipt
    func prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
        expectedCurrentTurnID: String,
        acceptedDispatchTurnID: String
    ) async -> Bool
    func interruptUserTurn(expectedTurnID: String) async throws -> CodexTurnInterruptReceipt
    func interruptUserTurn(expectedThreadID: String, expectedTurnID: String, answering receipt: CodexServerRequestReceipt) async throws -> CodexTurnInterruptReceipt
    func reconcileAndInterruptCurrentTurn() async throws -> CodexTurnInterruptReceipt
    func compactThread() async throws
    func getThreadGoal() async throws -> CodexNativeSessionController.ThreadGoal?
    func setThreadGoalObjective(_ objective: String) async throws -> CodexNativeSessionController.ThreadGoal
    func setThreadGoalStatus(_ status: CodexNativeSessionController.ThreadGoalStatus) async throws -> CodexNativeSessionController.ThreadGoal
    func clearThreadGoal() async throws -> Bool
    func listHooksForCurrentWorkspace() async throws -> CodexHookInventory
    func trustHooksForCurrentWorkspace(
        expectedCandidates: [CodexHookTrustCandidate],
        expectedInventoryFingerprint: String
    ) async throws -> CodexHookInventory
    func pendingTurnFailure(turnID: String?) async -> CodexNativeSessionController.TurnFailure?
    func acknowledgePendingTurnFailure(
        turnID: String?,
        failure: CodexNativeSessionController.TurnFailure
    ) async
    func cancelCurrentTurn() async
    func cleanupConversation(_ handle: ProviderConversationCleanupHandle, action: ProviderConversationCleanupAction) async -> ProviderConversationCleanupOutcome
    func shutdown() async
    func revokeComputerUseAutoApproval()
    @discardableResult
    func respondToServerRequest(receipt: CodexServerRequestReceipt, result: [String: Any]) async -> CodexServerResponseDelivery
}

/// Written means the originating transport accepted the response line, not that Codex acted on it.
package enum CodexServerResponseDelivery: Equatable {
    case written
    case refused
    case failed
}

package extension CodexSessionControlling {
    func prepareUserTurnPermissions() async {}

    func startUserTurnWithPreparedPermissions(
        text: String,
        attachments: [AgentFileAttachment],
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?,
        isolation _: isolated (any Actor)? = #isolation,
        retryText _: () throws -> String? = { nil }
    ) async throws -> CodexTurnStartReceipt {
        try await startUserTurn(
            text: text, attachments: attachments, model: model,
            reasoningEffort: reasoningEffort, serviceTier: serviceTier
        )
    }

    func revokeComputerUseAutoApproval() {}

    var currentSessionReference: CodexNativeSessionController.SessionRef? {
        nil
    }

    func routingProcessID() async -> pid_t? {
        nil
    }

    func outstandingBlockingNativeToolCallNames() async -> [String] {
        []
    }

    func listHooksForCurrentWorkspace() async throws -> CodexHookInventory {
        throw CodexHookTrustError.unsupportedMethod(method: "hooks/list")
    }

    func trustHooksForCurrentWorkspace(
        expectedCandidates _: [CodexHookTrustCandidate],
        expectedInventoryFingerprint _: String
    ) async throws -> CodexHookInventory {
        throw CodexHookTrustError.unsupportedMethod(method: "config/batchWrite")
    }

    func cleanupConversation(_ handle: ProviderConversationCleanupHandle, action: ProviderConversationCleanupAction) async -> ProviderConversationCleanupOutcome {
        .unsupported(message: "Codex runtime has no local API for \(action.rawValue) cleanup of conversations.")
    }
}

package extension CodexNativeSessionController {
    typealias CommandExecutionRunningUpdate = CodexCommandExecutionRunningUpdate

    typealias ItemScope = CodexItemScope

    struct AssistantCompletionPayload: Equatable {
        package let scope: ItemScope
        package let text: String

        package init(scope: ItemScope, text: String) {
            self.scope = scope
            self.text = text
        }
    }

    struct TurnFailure: Equatable {
        package let message: String
        package let codexErrorInfo: String?
        package let additionalDetails: String?

        package init(
            message: String,
            codexErrorInfo: String? = nil,
            additionalDetails: String? = nil
        ) {
            self.message = message
            self.codexErrorInfo = codexErrorInfo
            self.additionalDetails = additionalDetails
        }
    }

    struct TurnScope: Hashable {
        package let threadID: String
        package let turnID: String

        package init(threadID: String, turnID: String) {
            self.threadID = threadID
            self.turnID = turnID
        }
    }

    struct ReasoningDeltaPayload: Equatable {
        package enum Kind: Equatable {
            case summary
            case text
        }

        package let text: String
        package let kind: Kind
        package let itemID: String?
        package let groupID: String?
        package let index: Int?
        package let scope: ItemScope?

        package init(
            text: String,
            kind: Kind,
            itemID: String?,
            groupID: String?,
            index: Int?,
            scope: ItemScope?
        ) {
            self.text = text
            self.kind = kind
            self.itemID = itemID
            self.groupID = groupID
            self.index = index
            self.scope = scope
        }
    }

    struct ReasoningCompletionPayload: Equatable {
        package let scope: ItemScope
        package let summary: [String]
        package let content: [String]

        package init(scope: ItemScope, summary: [String], content: [String]) {
            self.scope = scope
            self.summary = summary
            self.content = content
        }
    }

    struct AssistantEmittedTextState {
        var itemID: String?
        var text: String
    }

    struct FileChangeStreamState {
        let itemID: String
        let invocationID: UUID?
        var argsJSON: String?
        var latestResultJSON: String?
        var accumulatedOutput: String
        var status: String
    }

    enum CommandExecutionEventFamily {
        case raw
        case normalized
    }

    struct CommandExecutionMirrorState {
        let family: CommandExecutionEventFamily
        var lastSeenAt: Date
    }

    enum TurnStatus {
        case completed
        case interrupted
        case failed
    }

    struct ChatgptAuthTokensRefreshRequest: Equatable {
        package enum Reason: Equatable {
            case unauthorized
        }

        package let requestID: CodexAppServerRequestID
        package let reason: Reason
        package let previousAccountID: String?

        package init(
            requestID: CodexAppServerRequestID,
            reason: Reason,
            previousAccountID: String?
        ) {
            self.requestID = requestID
            self.reason = reason
            self.previousAccountID = previousAccountID
        }
    }

    struct ChatgptAuthTokensRefreshResponse: Equatable {
        package let accessToken: String
        package let chatgptAccountID: String
        package let chatgptPlanType: String?

        package init(
            accessToken: String,
            chatgptAccountID: String,
            chatgptPlanType: String? = nil
        ) {
            self.accessToken = accessToken
            self.chatgptAccountID = chatgptAccountID
            self.chatgptPlanType = chatgptPlanType
        }

        package var payload: [String: Any] {
            var result: [String: Any] = [
                "accessToken": accessToken,
                "chatgptAccountId": chatgptAccountID
            ]
            if let chatgptPlanType {
                result["chatgptPlanType"] = chatgptPlanType
            }
            return result
        }
    }

    struct ServerRequestIssue: Equatable {
        package enum Kind: String, Equatable {
            case authTokensRefreshInvalidParams = "auth-tokens-refresh-invalid-params"
            case authTokensRefreshUnavailable = "auth-tokens-refresh-unavailable"
            case authTokensRefreshFailed = "auth-tokens-refresh-failed"
            case requestUserInputInvalidParams = "request-user-input-invalid-params"
            case mcpElicitationInvalidParams = "mcp-elicitation-invalid-params"
            case mcpElicitationUnsupported = "mcp-elicitation-unsupported"
            case permissionsRequestUnsupported = "permissions-request-unsupported"
            case dynamicToolCallUnsupported = "dynamic-tool-call-unsupported"
            case unsupportedMethod = "unsupported-method"
        }

        package let requestID: CodexAppServerRequestID
        package let method: String
        package let kind: Kind
        package let message: String

        package init(
            requestID: CodexAppServerRequestID,
            method: String,
            kind: Kind,
            message: String
        ) {
            self.requestID = requestID
            self.method = method
            self.kind = kind
            self.message = message
        }
    }

    struct LivenessActivity: Equatable {
        package enum Kind: String, Equatable {
            case threadStatusChanged = "thread-status-changed"
            case turnPlanUpdated = "turn-plan-updated"
            case turnDiffUpdated = "turn-diff-updated"
            case itemPlanDelta = "item-plan-delta"
            case mcpToolProgress = "mcp-tool-progress"
            case commandOrProcessOutput = "command-or-process-output"
            case processExited = "process-exited"
            case hookLifecycle = "hook-lifecycle"
            case protocolMetadata = "protocol-metadata"
            case warning
            case deprecationNotice = "deprecation-notice"
            case serverRequestResolved = "server-request-resolved"
        }

        package let kind: Kind
        package let method: String
        package let threadID: String?
        package let turnID: String?
        package let itemID: String?
        package let activeFlags: [String]
        package let message: String?

        package init(
            kind: Kind,
            method: String,
            threadID: String?,
            turnID: String?,
            itemID: String?,
            activeFlags: [String],
            message: String?
        ) {
            self.kind = kind
            self.method = method
            self.threadID = threadID
            self.turnID = turnID
            self.itemID = itemID
            self.activeFlags = activeFlags
            self.message = message
        }
    }

    struct ErrorNotification: Equatable {
        package let message: String
        package let willRetry: Bool?
        package let threadID: String?
        package let turnID: String?
        package let itemID: String?
        /// Codex's underlying error text, e.g. the provider's capacity message on a retry notice.
        package let additionalDetails: String?
        /// Codex's structured error classification, rendered as text (JSON for object payloads).
        package let codexErrorInfo: String?

        package init(
            message: String,
            willRetry: Bool?,
            threadID: String?,
            turnID: String?,
            itemID: String? = nil,
            additionalDetails: String? = nil,
            codexErrorInfo: String? = nil
        ) {
            self.message = message
            self.willRetry = willRetry
            self.threadID = threadID
            self.turnID = turnID
            self.itemID = itemID
            self.additionalDetails = additionalDetails
            self.codexErrorInfo = codexErrorInfo
        }
    }

    typealias ChatgptAuthTokensRefreshHandler = @Sendable (ChatgptAuthTokensRefreshRequest) async throws -> ChatgptAuthTokensRefreshResponse

    /// Original MCP item.id from the pinned native stream, alongside the local display UUID.
    typealias MCPToolIdentity = CodexMCPToolIdentity

    struct ResponseUsage: Equatable {
        package let inputTokens: Int
        package let outputTokens: Int

        package init(inputTokens: Int, outputTokens: Int) {
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
        }
    }

    enum Event {
        case assistantDelta(String)
        case canonicalAssistantDelta(text: String, scope: ItemScope)
        case assistantCompleted(AssistantCompletionPayload)
        case reasoningDelta(ReasoningDeltaPayload)
        case reasoningCompleted(ReasoningCompletionPayload)
        case tokenUsage(AgentContextUsage)
        case responseUsage(threadID: String, turnID: String, responseID: String?, usage: ResponseUsage?)
        case turnStarted(turnID: String?)
        case turnCompleted(turnID: String?, status: TurnStatus, failure: TurnFailure? = nil)
        case contextCompacted(turnID: String?)
        case approvalRequest(AgentApprovalRequest)
        case permissionsRequest(AgentPermissionsRequest)
        case requestUserInput(AgentRequestUserInputRequest)
        case mcpElicitationRequest(AgentMCPElicitationRequest)
        case serverRequestIssue(ServerRequestIssue)
        case toolCall(name: String, invocationID: UUID?, argsJSON: String?, mcpIdentity: MCPToolIdentity? = nil)
        case toolResult(name: String, invocationID: UUID?, argsJSON: String?, resultJSON: String, isError: Bool?, mcpIdentity: MCPToolIdentity? = nil)
        case commandExecutionRunning(CommandExecutionRunningUpdate)
        case livenessActivity(LivenessActivity)
        case errorNotification(ErrorNotification)
        case error(String)
        case system(String)
    }

    struct SessionRef: Equatable {
        package var conversationID: String
        package var rolloutPath: String?
        package var model: String?
        package var reasoningEffort: String?
        /// How the thread's base instructions were chosen at start; nil when unknown.
        package var instructionMode: CodexThreadInstructionMode?

        package init(
            conversationID: String,
            rolloutPath: String? = nil,
            model: String? = nil,
            reasoningEffort: String? = nil,
            instructionMode: CodexThreadInstructionMode? = nil
        ) {
            self.conversationID = conversationID
            self.rolloutPath = rolloutPath
            self.model = model
            self.reasoningEffort = reasoningEffort
            self.instructionMode = instructionMode
        }
    }

    enum ThreadGoalStatus: String, Equatable {
        case active
        case paused
        case blocked
        case usageLimited
        case budgetLimited
        case complete
    }

    struct ThreadGoal: Equatable {
        package let threadID: String
        package let objective: String
        package let status: ThreadGoalStatus
        package let tokenBudget: Int64?
        package let tokensUsed: Int64
        package let timeUsedSeconds: Int64
        package let createdAt: Int64
        package let updatedAt: Int64

        package init(
            threadID: String,
            objective: String,
            status: ThreadGoalStatus,
            tokenBudget: Int64?,
            tokensUsed: Int64,
            timeUsedSeconds: Int64,
            createdAt: Int64,
            updatedAt: Int64
        ) {
            self.threadID = threadID
            self.objective = objective
            self.status = status
            self.tokenBudget = tokenBudget
            self.tokensUsed = tokensUsed
            self.timeUsedSeconds = timeUsedSeconds
            self.createdAt = createdAt
            self.updatedAt = updatedAt
        }
    }

    struct ThreadSnapshot: Equatable {
        package enum RuntimeStatus: Equatable {
            case notLoaded
            case idle
            case systemError
            case active(activeFlags: [String])

            package var isActive: Bool {
                if case .active = self {
                    return true
                }
                return false
            }
        }

        package struct ToolItemObservation: Equatable {
            package enum Kind: Equatable {
                case commandExecution
                case mcpToolCall
                case dynamicToolCall
                case fileChange
            }

            package enum Status: Equatable {
                case inProgress
                case terminal
                case unknown
            }

            package let turnID: String
            package let itemID: String
            package let invocationID: UUID?
            package let kind: Kind
            package let toolName: String?
            package let processID: String?
            package let status: Status

            package init(
                turnID: String,
                itemID: String,
                invocationID: UUID?,
                kind: Kind,
                toolName: String?,
                processID: String?,
                status: Status
            ) {
                self.turnID = turnID
                self.itemID = itemID
                self.invocationID = invocationID
                self.kind = kind
                self.toolName = toolName
                self.processID = processID
                self.status = status
            }
        }

        package let conversationID: String
        package let rolloutPath: String?
        package let model: String?
        package let reasoningEffort: String?
        package let runtimeStatus: RuntimeStatus
        package let currentTurnID: String?
        package let activeTurnIDs: [String]
        /// False when bounded metadata omits older turns; absence cannot prove uniqueness.
        /// Describes pagination coverage, not whether turn metadata or items were requested.
        package let hasCompleteTurnMetadata: Bool
        /// Identifier paired with `latestTurnStatus`; this is the last terminal turn, not an active turn.
        package let latestTerminalTurnID: String?
        package let latestTurnStatus: TurnStatus?
        package let latestTurnFailure: TurnFailure?
        package let activeToolItems: [ToolItemObservation]
        package let hasAuthoritativeActiveTurnItems: Bool

        package init(
            conversationID: String,
            rolloutPath: String?,
            model: String?,
            reasoningEffort: String?,
            runtimeStatus: RuntimeStatus,
            currentTurnID: String?,
            activeTurnIDs: [String],
            hasCompleteTurnMetadata: Bool = true,
            latestTerminalTurnID: String? = nil,
            latestTurnStatus: TurnStatus?,
            latestTurnFailure: TurnFailure? = nil,
            activeToolItems: [ToolItemObservation] = [],
            hasAuthoritativeActiveTurnItems: Bool = false
        ) {
            self.conversationID = conversationID
            self.rolloutPath = rolloutPath
            self.model = model
            self.reasoningEffort = reasoningEffort
            self.runtimeStatus = runtimeStatus
            self.currentTurnID = currentTurnID
            self.activeTurnIDs = activeTurnIDs
            self.hasCompleteTurnMetadata = hasCompleteTurnMetadata
            self.latestTerminalTurnID = latestTerminalTurnID
            self.latestTurnStatus = latestTurnStatus
            self.latestTurnFailure = latestTurnFailure
            self.activeToolItems = activeToolItems
            self.hasAuthoritativeActiveTurnItems = hasAuthoritativeActiveTurnItems
        }

        package var sessionRef: SessionRef {
            SessionRef(
                conversationID: conversationID,
                rolloutPath: rolloutPath,
                model: model,
                reasoningEffort: reasoningEffort
            )
        }

        package var activeFlags: [String] {
            if case let .active(activeFlags) = runtimeStatus {
                return activeFlags
            }
            return []
        }

        package var hasActiveTurn: Bool {
            runtimeStatus.isActive || !activeTurnIDs.isEmpty
        }
    }

    struct Options {
        /// Timeout for setup/control-plane requests (initialize, thread/start, thread/resume).
        /// A finite timeout prevents indefinite hangs when the app-server becomes wedged.
        /// Does NOT apply to turn/start, which can block for extended model reasoning.
        package var requestTimeout: TimeInterval?
        package var exactResponseUsageEnabled = false
        package var host: any CodexNativeSessionControllerHost
        package var configOverridesProvider: () async -> [String: Any]
        package var authTokensRefreshHandler: ChatgptAuthTokensRefreshHandler?
        /// Process-level reasoning summary override for app-server launch.
        /// Nil preserves Codex process defaults; non-nil values are explicit process overrides.
        /// Agent Mode omits this so thread start/resume config is authoritative.
        package var processModelReasoningSummary: CodexOverrides.ReasoningSummary?

        /// Optional fail-closed RepoPrompt MCP provisioning validator override, applied by
        /// `startOrResume` only for a child that expects RepoPrompt MCP tools; when nil,
        /// delegates to `host.ensureRepoPromptMCPProvisioning(runtime:)`.
        package var repoPromptMCPProvisioner: ((CodexProviderRuntime.Runtime) async throws -> Void)?

        package init(
            requestTimeout: TimeInterval? = nil,
            exactResponseUsageEnabled: Bool = false,
            host: any CodexNativeSessionControllerHost = DefaultCodexNativeSessionControllerHost(),
            configOverridesProvider: @escaping () async -> [String: Any] = { [:] },
            authTokensRefreshHandler: ChatgptAuthTokensRefreshHandler? = nil,
            processModelReasoningSummary: CodexOverrides.ReasoningSummary? = nil,
            repoPromptMCPProvisioner: ((CodexProviderRuntime.Runtime) async throws -> Void)? = nil
        ) {
            self.requestTimeout = requestTimeout
            self.exactResponseUsageEnabled = exactResponseUsageEnabled
            self.host = host
            self.configOverridesProvider = configOverridesProvider
            self.authTokensRefreshHandler = authTokensRefreshHandler
            self.processModelReasoningSummary = processModelReasoningSummary
            self.repoPromptMCPProvisioner = repoPromptMCPProvisioner
        }
    }

    enum ClientShutdownBehavior {
        case none
        case stopOnShutdown
    }

    struct HookTrustFaultInjection {
        package let settlementRecoveryExecutor: (@Sendable () async throws -> Void)?
        package let mutationExecutor: CodexHookTrustMutationExecutor?
        package let threadRebindCommitPreparation: (@Sendable () async -> Void)?

        package init(
            settlementRecoveryExecutor: (@Sendable () async throws -> Void)? = nil,
            mutationExecutor: CodexHookTrustMutationExecutor? = nil,
            threadRebindCommitPreparation: (@Sendable () async -> Void)? = nil
        ) {
            self.settlementRecoveryExecutor = settlementRecoveryExecutor
            self.mutationExecutor = mutationExecutor
            self.threadRebindCommitPreparation = threadRebindCommitPreparation
        }
    }

    enum ThreadMemoryMode: String {
        case enabled
        case disabled
    }

    enum LifecycleState {
        case fresh
        case binding
        case active
        case shuttingDown
        case terminated
    }

    enum BufferedInbound {
        case notification(CodexAppServerClient.Notification)
        case serverRequest(CodexAppServerClient.ServerRequest)
    }

    enum InboundStreamKind {
        case notifications
        case serverRequests

        var sourceDescription: String {
            switch self {
            case .notifications: "notifications"
            case .serverRequests: "serverRequests"
            }
        }
    }

    struct LifecycleAuthorityReconciliationLineage: Equatable {
        let expectedCurrentTurnID: String
        let acceptedDispatchTurnID: String
    }

    enum LifecycleAuthorityObservationKind: Equatable {
        case started
        case completed
    }

    struct LifecycleAuthorityObservation: Equatable {
        let lineage: LifecycleAuthorityReconciliationLineage
        let kind: LifecycleAuthorityObservationKind
    }

    struct ThreadBindingContext {
        let existing: SessionRef?
        let baseInstructions: String
        let developerInstructions: String?
        let instructionMode: CodexThreadInstructionMode?
        let model: String?
        let reasoningEffort: String?
        let serviceTier: String?
    }
}

extension CodexNativeSessionController: CodexSessionControlling {}

package enum CodexSessionControllerError: LocalizedError {
    case attachmentsUnsupported
    case emptyUserTurn
    case invalidResumeReferenceMissingThreadID
    case invalidLifecycleState(String)

    package var errorDescription: String? {
        switch self {
        case .attachmentsUnsupported:
            "This Codex session controller does not support image attachments."
        case .emptyUserTurn:
            "Cannot send an empty user turn."
        case .invalidResumeReferenceMissingThreadID:
            "Cannot resume this Codex thread because its saved thread ID is missing. Start a new Codex thread instead."
        case let .invalidLifecycleState(description):
            "This Codex session controller cannot be started because it is \(description). Create a new controller instance."
        }
    }
}

package extension CodexSessionControlling {
    func acknowledgePendingTurnFailure(
        turnID _: String?,
        failure _: CodexNativeSessionController.TurnFailure
    ) async {}

    func pendingTurnFailure(
        turnID _: String?
    ) async -> CodexNativeSessionController.TurnFailure? {
        nil
    }

    func prepareLifecycleAuthorityReconciliationAfterAcceptedMismatch(
        expectedCurrentTurnID _: String,
        acceptedDispatchTurnID _: String
    ) async -> Bool {
        true
    }

    func readThreadSnapshot(
        includeTurns _: Bool,
        timeout _: TimeInterval?
    ) async throws -> CodexNativeSessionController.ThreadSnapshot {
        assertionFailure("\(type(of: self)) must implement readThreadSnapshot(includeTurns:timeout:)")
        throw CodexAppServerClient.ClientError.invalidResponse
    }

    func readNativeToolProbeSnapshot(
        expectedTurnID _: String,
        timeout: TimeInterval?
    ) async throws -> CodexNativeSessionController.ThreadSnapshot {
        try await readThreadSnapshot(includeTurns: true, timeout: timeout)
    }

    func setThreadName(_: String, threadID _: String?) async throws {}

    func reconcileAndInterruptCurrentTurn() async throws -> CodexTurnInterruptReceipt {
        await cancelCurrentTurn()
        return CodexTurnInterruptReceipt(interruptedTurnID: "<legacy-cancel>")
    }

    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        try await startOrResume(existing: existing, baseInstructions: baseInstructions)
    }

    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        model: String?,
        reasoningEffort: String?,
        serviceTier _: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        try await startOrResume(
            existing: existing,
            baseInstructions: baseInstructions,
            model: model,
            reasoningEffort: reasoningEffort
        )
    }

    func startOrResume(
        existing: CodexNativeSessionController.SessionRef?,
        baseInstructions: String,
        developerInstructions _: String?,
        model: String?,
        reasoningEffort: String?,
        serviceTier: String?
    ) async throws -> CodexNativeSessionController.SessionRef {
        try await startOrResume(
            existing: existing,
            baseInstructions: baseInstructions,
            model: model,
            reasoningEffort: reasoningEffort,
            serviceTier: serviceTier
        )
    }

    func compactThread() async throws {
        assertionFailure("\(type(of: self)) must implement compactThread()")
        throw CodexAppServerClient.ClientError.invalidResponse
    }

    func getThreadGoal() async throws -> CodexNativeSessionController.ThreadGoal? {
        assertionFailure("\(type(of: self)) must implement getThreadGoal()")
        throw CodexAppServerClient.ClientError.invalidResponse
    }

    func setThreadGoalObjective(_: String) async throws -> CodexNativeSessionController.ThreadGoal {
        assertionFailure("\(type(of: self)) must implement setThreadGoalObjective(_:)")
        throw CodexAppServerClient.ClientError.invalidResponse
    }

    func setThreadGoalStatus(_: CodexNativeSessionController.ThreadGoalStatus) async throws -> CodexNativeSessionController.ThreadGoal {
        assertionFailure("\(type(of: self)) must implement setThreadGoalStatus(_:)")
        throw CodexAppServerClient.ClientError.invalidResponse
    }

    func clearThreadGoal() async throws -> Bool {
        assertionFailure("\(type(of: self)) must implement clearThreadGoal()")
        throw CodexAppServerClient.ClientError.invalidResponse
    }
}
