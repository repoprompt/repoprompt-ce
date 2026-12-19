import Foundation
import OSLog
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation

package final class CodexNativeSessionController {
    struct InboundStreamTaskRecord {
        let token: UUID
        let transportGeneration: UInt64
        let task: Task<Void, Never>
    }

    package let perfRecorder: any CodexSessionPerfRecording

    #if DEBUG
        package func debugRecordLifecyclePhaseForTesting() async {
            await recordLifecyclePhase(
                .runtimeResolution,
                outcome: .succeeded,
                startMS: perfRecorder.timestampMSIfEnabled(),
                includeTransportGeneration: false
            )
        }
    #endif

    static let logger = Logger(
        subsystem: "com.repoprompt.agents",
        category: "CodexNativeSessionController"
    )

    static func logCodexDebug(if enabled: Bool, _ message: @autoclosure () -> String) {
        #if DEBUG
            guard enabled else { return }
            print(message())
        #endif
    }

    func logCodexDebug(_ message: @autoclosure () -> String) {
        Self.logCodexDebug(if: options.host.isDebugLoggingEnabled, message())
    }

    #if DEBUG
        static func lifecycleOutcome(for error: Error) -> CodexSessionPerfLifecycleOutcome {
            error is CancellationError ? .cancelled : .failed
        }

        func recordLifecyclePhase(
            _ phase: CodexSessionPerfLifecyclePhase,
            outcome: CodexSessionPerfLifecycleOutcome,
            startMS: Double?,
            includeTransportGeneration: Bool
        ) async {
            guard startMS != nil else { return }
            let transportGeneration: UInt64? = if includeTransportGeneration {
                await client.debugTransportGeneration()
            } else {
                nil
            }
            perfRecorder.recordCodexLifecyclePhase(
                phase,
                outcome: outcome,
                startMS: startMS,
                tabID: tabID,
                transportGeneration: transportGeneration
            )
        }
    #endif

    static let maxCompletedCanonicalItemScopes = 512
    static let maxCanonicalCompletionTurnIDs = 128
    static let maxPendingTurnFailures = 64
    static let hookTrustWriteMutex = AsyncMutex()
    static let maxHookTrustWriteSettlementDeadline: TimeInterval = 30
    package static let computerUseMCPServerName = RepoPromptToolNameResolver.computerUseMCPServerName
    // Controller-scoped: never follows a live settings toggle while requests are outstanding.
    var computerUseRequiresUserReview = false
    var computerUseAutoApprovalRevoked = false
    var computerUseScopePrepared = false
    var computerUseAcceptedClientPath: String?
    var effectiveComputerUseServerNames: [String] = []
    static let removedSyntheticNotificationMethods: Set<String> = [
        "item/file_change/output_delta",
        "codex/event/item_fileChange_outputDelta",
        "codex/event/item_file_change_output_delta",
        "item/command_execution/output_delta",
        "codex/event/item_commandExecution_outputDelta",
        "codex/event/item_command_execution_output_delta",
        "item/command_execution/terminal_interaction",
        "codex/event/item_commandExecution_terminalInteraction",
        "codex/event/item_command_execution_terminal_interaction",
        "thread/token_usage/updated",
        "codex/event/thread_tokenUsage_updated",
        "codex/event/thread_token_usage_updated",
        "codex/event/item_commandExecution_started",
        "codex/event/item_commandExecution_completed",
        "codex/event/item_command_execution_started",
        "codex/event/item_command_execution_completed",
        "codex/event/item_fileChange_started",
        "codex/event/item_fileChange_completed",
        "codex/event/item_file_change_started",
        "codex/event/item_file_change_completed",
        "item_command_execution_started",
        "item_command_execution_completed",
        "item_file_change_started",
        "item_file_change_completed",
        "item/mcp_tool_call/progress",
        "command/exec/output_delta",
        "process/output_delta",
        "deprecation_notice",
        "server_request/resolved"
    ]
    package static let rawEventLogFilePathKey = "codexRawEventLogFilePath"
    package static let lastRawEventLogFilePathKey = "codexLastRawEventLogFilePath"
    static let rawEventTimestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    package let client: CodexAppServerClient
    package let runID: UUID
    package let tabID: UUID
    package let windowID: Int
    /// Launch/execution directory pair; kept whole so the two roles cannot
    /// drift apart through partial initialization or copying.
    package let workspacePaths: CodexRuntimeWorkspacePaths
    package let options: Options
    package let clientShutdownBehavior: ClientShutdownBehavior
    package let expectedMCPClientName: String?
    let requestExecutor: (@Sendable (String, [String: Any]?, TimeInterval?) async throws -> [String: Any])?
    let serverRequestResponseExecutor: (@Sendable (CodexServerRequestReceipt, [String: Any]) async throws -> Void)?
    let hookTrustFaultInjection: HookTrustFaultInjection
    let rawEventFileLoggingEnabled: Bool
    var rawEventLogFileURL: URL?
    var rawEventLogFileThreadID: String?
    var hasWrittenRawEventLogHeader = false

    var threadID: String?
    var threadPath: String?
    var activeSessionReference: SessionRef?
    var threadBindingContext: ThreadBindingContext?
    // Captured from the client's authoritative launch resolution, never independently resolved.
    var usesBoundedThreadSnapshots = false
    package static let snapshotTurnLimit = 32

    package static func supportsBoundedThreadSnapshots(_ version: CodexProviderRuntime.Version) -> Bool {
        version >= CodexProviderRuntime.Version(major: 0, minor: 164, patch: 0)
    }

    /// Oldest runtime validated to start threads on Codex's own model instructions. This is a
    /// behavioral floor, not a wire requirement: `developerInstructions` and `baseInstructions`
    /// predate it and are enforced by the app-server schema gate. Newer runtimes stay eligible so a
    /// routine Codex bump cannot silently revert new threads to RepoPrompt's replacement base.
    package static let nativeModelInstructionsMinimumVersion = CodexProviderRuntime.Version(major: 0, minor: 170, patch: 0)

    package static func supportsNativeModelInstructions(_ version: CodexProviderRuntime.Version) -> Bool {
        version >= nativeModelInstructionsMinimumVersion
    }

    /// Codex uses a provided `developerInstructions` value instead of the configured
    /// `developer_instructions`, so RepoPrompt appends the configured value to its note.
    package static func composeDeveloperInstructions(note: String, configured: String?) -> String {
        guard let configured = configured?.trimmingCharacters(in: .whitespacesAndNewlines),
              !configured.isEmpty
        else { return note }
        return note + "\n\n" + configured
    }

    package static func configuredDeveloperInstructions(fromConfigRead result: [String: Any]) -> String? {
        (result["config"] as? [String: Any])?["developer_instructions"] as? String
    }

    /// Coalesces whitespace and falls back to "Agent Session" when empty.
    package static func validatedThreadName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = trimmed
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return collapsed.isEmpty ? "Agent Session" : collapsed
    }

    package struct ThreadInstructionResolution: Equatable {
        package let mode: CodexThreadInstructionMode?
        /// RepoPrompt's note for this bind, before configured developer instructions are appended.
        package let developerInstructions: String?

        package init(mode: CodexThreadInstructionMode?, developerInstructions: String?) {
            self.mode = mode
            self.developerInstructions = developerInstructions
        }
    }

    /// Decides one bind's instruction mode and developer note.
    ///
    /// A new thread uses Codex's own base instructions when the coordinator offers the note and the
    /// runtime meets the validated floor. A resume keeps the mode the thread started with, because
    /// app-server never rebases a resumed thread; the coordinator offers the note from that mode.
    /// Conversations saved before modes were recorded keep #1833's bundled-runtime condition, with
    /// the floor instead of its exact pin, so external legacy threads do not gain a duplicate note.
    package static func resolveThreadInstructions(
        existing: SessionRef?,
        offeredDeveloperInstructions: String?,
        isBundledRuntime: Bool,
        runtimeVersion: CodexProviderRuntime.Version
    ) -> ThreadInstructionResolution {
        guard let existing else {
            let usesNativeBase = offeredDeveloperInstructions != nil && supportsNativeModelInstructions(runtimeVersion)
            return ThreadInstructionResolution(
                mode: usesNativeBase ? .native : .legacy,
                developerInstructions: usesNativeBase ? offeredDeveloperInstructions : nil
            )
        }
        guard let mode = existing.instructionMode else {
            // The mode stays unknown: Codex does not report how a thread's base was chosen, and
            // guessing legacy would strip a native thread's only RepoPrompt guidance. Re-sending
            // the note on each resume does not accumulate copies, because Codex replaces the
            // thread's developer instructions rather than appending them.
            let mayCarryNote = isBundledRuntime && supportsNativeModelInstructions(runtimeVersion)
            return ThreadInstructionResolution(
                mode: nil,
                developerInstructions: mayCarryNote ? offeredDeveloperInstructions : nil
            )
        }
        return ThreadInstructionResolution(mode: mode, developerInstructions: offeredDeveloperInstructions)
    }

    package static var snapshotTurnPageParams: [String: Any] {
        ["limit": snapshotTurnLimit, "sortDirection": "desc", "itemsView": "notLoaded"]
    }

    var routingCurrentTurnID: String?
    var authoritativeLifecycleTurnID: String?
    var activeTurnIDs: Set<String> = []
    var activeTurnOrder: [String] = []
    var activeTurnIDsWithObservedActivity: Set<String> = []
    var pendingLifecycleAuthorityReconciliation: LifecycleAuthorityReconciliationLineage?
    var lifecycleAuthorityObservations: [LifecycleAuthorityObservation] = []
    var assistantEmittedTextByTurnID: [String: AssistantEmittedTextState] = [:]
    var completedCanonicalItemScopes: Set<ItemScope> = []
    var completedCanonicalItemScopeOrder: [ItemScope] = []
    var canonicalAssistantCompletionTurnIDs: Set<String> = []
    var canonicalAssistantCompletionTurnOrder: [String] = []
    var canonicalContextCompactionTurnIDs: Set<String> = []
    var canonicalContextCompactionTurnOrder: [String] = []
    var deprecatedContextCompactionTurnIDs: Set<String> = []
    var deprecatedContextCompactionTurnOrder: [String] = []
    var pendingTurnFailuresByScope: [TurnScope: TurnFailure] = [:]
    var pendingTurnFailureScopeOrder: [TurnScope] = []
    var fileChangeStateByItemID: [String: FileChangeStreamState] = [:]
    /// Item IDs whose fileChange lifecycle has reached terminal (completed) state.
    /// Used to suppress late output deltas that arrive after completion.
    var terminalFileChangeItemIDs: Set<String> = []
    var commandExecutionMirrorStateByItemID: [String: CommandExecutionMirrorState] = [:]
    var appServerRequestValueStyle: CodexAppServerRequestValueStyle = .configStyle

    package var hasActiveThread: Bool {
        threadID?.isEmpty == false
    }

    package func routingProcessID() async -> pid_t? {
        await client.activeExpectedAgentPID(for: runID)
    }

    package var currentSessionReference: SessionRef? {
        guard var reference = activeSessionReference else { return nil }
        reference.instructionMode = threadBindingContext?.instructionMode
        return reference
    }

    let inboundStreamInstallationMutex = AsyncMutex()
    let inboundStreamTaskLock = NSLock()
    /// Protected by `inboundStreamTaskLock`.
    var notificationTask: InboundStreamTaskRecord?
    /// Protected by `inboundStreamTaskLock`.
    var serverRequestTask: InboundStreamTaskRecord?
    var eventsContinuation: AsyncStream<Event>.Continuation?
    let eventsContinuationLock = NSLock()
    let eventHandlingMutex = AsyncMutex()
    let hookOperationMutex = AsyncMutex()
    let hookTrustSettlementStateLock = NSLock()
    /// Protected by `hookTrustSettlementStateLock`. While set, inbound stream closure
    /// belongs to a planned unsettled-write retirement and must not terminalize this
    /// otherwise reusable controller.
    var retiringHookTrustGeneration: UInt64?
    /// Protected by `hookTrustSettlementStateLock`. Generations are monotonic and
    /// retained so a cancelled handler that exits after recovery remains suppressed.
    var retiredHookTrustTransportGenerations: Set<UInt64> = []
    let eventsStream: AsyncStream<Event>
    /// Protected by `eventsContinuationLock`.
    var lifecycleState: LifecycleState = .fresh
    /// Protected by `eventsContinuationLock`. All retirement callers join this one teardown.
    var shutdownTask: Task<Void, Never>?

    /// Must be called inside `withEventsStateLock`.
    package var isAcceptingRoutingCleanupUnsafe: Bool {
        shutdownTask == nil && lifecycleState != .shuttingDown && lifecycleState != .terminated
    }

    #if DEBUG
        package enum ShutdownPhase: Equatable {
            case joined(isOwner: Bool)
            case waitingForEventDrain
            case eventStateCleared
            case finished
        }

        /// Configure before starting controller work; observations never run under the state lock.
        package var test_shutdownObserver: (@Sendable (ShutdownPhase) -> Void)?
    #endif
    /// One-shot flag preventing double-emission of transport-closed events when both
    /// notification and serverRequest streams end. Protected by `eventsContinuationLock`.
    /// Never reset — this controller is single-use (coordinator creates a fresh instance on reconnect).
    var didHandleTransportEnd = false
    var emittedToolEventDedupKeys: Set<String> = []
    var isBindingSession = false
    var bufferedInbound: [BufferedInbound] = []
    let maxBufferedInbound = 128

    package var events: AsyncStream<Event> {
        eventsStream
    }

    package func ensureEventsStreamReady() {
        guard currentEventsContinuation() == nil else { return }
        _ = events
    }

    package func pendingTurnFailure(turnID: String?) async -> TurnFailure? {
        try? await eventHandlingMutex.withLock {
            guard let scope = pendingTurnFailureScope(preferredTurnID: turnID) else {
                return nil
            }
            return pendingTurnFailuresByScope[scope]
        }
    }

    package func acknowledgePendingTurnFailure(
        turnID: String?,
        failure: TurnFailure
    ) async {
        try? await eventHandlingMutex.withLock {
            guard let scope = pendingTurnFailureScope(preferredTurnID: turnID),
                  pendingTurnFailuresByScope[scope] == failure
            else {
                return
            }
            _ = takePendingTurnFailure(for: scope)
        }
    }

    static func alternateAppServerRequestValueStyle(
        for style: CodexAppServerRequestValueStyle
    ) -> CodexAppServerRequestValueStyle {
        switch style {
        case .configStyle:
            .camelCase
        case .camelCase:
            .configStyle
        }
    }

    static func shouldRetryWithAlternateAppServerRequestValueStyle(_ error: Error) -> Bool {
        let normalized = error.localizedDescription.lowercased()
        guard normalized.contains("unknown variant") else { return false }
        let markers = [
            "onrequest",
            "on-request",
            "onfailure",
            "on-failure",
            "unlesstrusted",
            "untrusted",
            "readonly",
            "read-only",
            "workspacewrite",
            "workspace-write",
            "dangerfullaccess",
            "danger-full-access"
        ]
        return markers.contains { normalized.contains($0) }
    }

    func requestWithCompatibleAppServerRequestValueStyle(
        method: String,
        timeout: TimeInterval?,
        useDefaultTimeout: Bool = true,
        isolation _: isolated (any Actor)? = #isolation,
        prepareRetry: (inout [String: Any]) throws -> Void = { _ in },
        paramsBuilder: (CodexAppServerRequestValueStyle) -> [String: Any]
    ) async throws -> [String: Any] {
        let attemptedStyle = appServerRequestValueStyle
        do {
            let params = paramsBuilder(attemptedStyle)
            try Task.checkCancellation()
            return try await performRequest(
                method: method,
                params: params,
                timeout: timeout,
                useDefaultTimeout: useDefaultTimeout
            )
        } catch {
            guard Self.shouldRetryWithAlternateAppServerRequestValueStyle(error) else {
                throw error
            }
            let fallbackStyle = Self.alternateAppServerRequestValueStyle(for: attemptedStyle)
            logCodexDebug(
                "[CodexNativeController] retrying \(method) with alternate request value style=\(String(describing: fallbackStyle)) after error=\(error.localizedDescription)"
            )
            var params = paramsBuilder(fallbackStyle)
            try Task.checkCancellation()
            try prepareRetry(&params)
            try Task.checkCancellation()
            let result = try await performRequest(
                method: method,
                params: params,
                timeout: timeout,
                useDefaultTimeout: useDefaultTimeout
            )
            appServerRequestValueStyle = fallbackStyle
            return result
        }
    }

    func performRequest(
        method: String,
        params: [String: Any]?,
        timeout: TimeInterval?,
        useDefaultTimeout: Bool = true
    ) async throws -> [String: Any] {
        if let requestExecutor {
            return try await requestExecutor(method, params, timeout)
        }
        return try await client.request(
            method: method,
            params: params,
            timeout: timeout,
            useDefaultTimeout: useDefaultTimeout
        )
    }

    func hookTrustService() -> CodexHookTrustService {
        CodexHookTrustService(
            requestExecutor: { [weak self] method, params, timeout in
                guard let self else { throw CodexAppServerClient.ClientError.invalidResponse }
                do {
                    if let requestExecutor {
                        return try await requestExecutor(method, params, timeout)
                    }
                    try await ensureHookTrustTransportReady()
                    return try await client.request(
                        method: method,
                        params: params,
                        timeout: timeout,
                        useDefaultTimeout: false
                    )
                } catch {
                    throw mapHookTrustRequestError(error)
                }
            },
            mutationExecutor: { [weak self] method, params, deadline in
                guard let self else { throw CodexAppServerClient.ClientError.invalidResponse }
                return try await executeHookTrustMutation(
                    method: method,
                    params: params,
                    deadline: deadline
                )
            },
            executionCWD: workspacePaths.executionDirectory,
            timeout: options.requestTimeout,
            writeSettlementDeadline: hookTrustWriteSettlementDeadline
        )
    }

    func executeHookTrustMutation(
        method: String,
        params: [String: Any]?,
        deadline: TimeInterval
    ) async throws -> CodexHookTrustMutationSettlement {
        let settlement: CodexHookTrustMutationSettlement
        do {
            if let mutationExecutor = hookTrustFaultInjection.mutationExecutor {
                settlement = try await mutationExecutor(method, params, deadline)
            } else if let requestExecutor {
                settlement = try await .response(requestExecutor(method, params, deadline))
            } else {
                try await ensureHookTrustTransportReady()
                settlement = try await .response(
                    client.requestWithSettlementDeadline(
                        method: method,
                        params: params,
                        deadline: deadline,
                        onUnsettled: { [weak self] generation in
                            self?.markHookTrustTransportRetiring(generation: generation)
                        }
                    )
                )
            }
        } catch {
            guard CodexAppServerClient.isTimeoutError(error)
                || CodexAppServerClient.isAmbiguousMutationError(error)
            else {
                throw mapHookTrustRequestError(error)
            }
            settlement = .unsettled
        }

        if case .unsettled = settlement {
            try await performHookTrustTransportRecovery()
        }
        return settlement
    }

    func mapHookTrustRequestError(_ error: Error) -> Error {
        guard case let CodexAppServerClient.ClientError.requestFailed(failure) = error,
              failure.code == -32601
        else {
            return error
        }
        return CodexHookTrustService.RequestError.unsupportedMethod
    }

    var hookTrustWriteSettlementDeadline: TimeInterval {
        guard let configured = options.requestTimeout,
              configured.isFinite,
              configured > 0
        else {
            return Self.maxHookTrustWriteSettlementDeadline
        }
        return min(configured, Self.maxHookTrustWriteSettlementDeadline)
    }

    func ensureHookTrustTransportReady() async throws {
        let canUseController = withEventsStateLock {
            lifecycleState == .binding || lifecycleState == .active
        }
        guard canUseController else {
            throw CodexAppServerClient.ClientError.processNotRunning
        }
        try await client.startIfNeeded()
        try await ensureInboundStreamsStartedForRecovery()
    }

    func markHookTrustTransportRetiring(generation: UInt64) {
        hookTrustSettlementStateLock.lock()
        retiringHookTrustGeneration = generation
        hookTrustSettlementStateLock.unlock()
        recordRetiredHookTrustGeneration(generation)
        Self.logger.error("Codex hook-trust mutation unsettled; retiring transport generation=\(generation, privacy: .public)")
        #if DEBUG
            perfRecorder.event(
                "provider.codex.hookTrust.transportRetiring",
                tabID: tabID,
                fields: [
                    "settlementDeadlineSeconds": String(hookTrustWriteSettlementDeadline),
                    "transportGeneration": String(generation)
                ]
            )
        #endif
    }

    func recordRetiredHookTrustGeneration(_ generation: UInt64) {
        hookTrustSettlementStateLock.lock()
        retiredHookTrustTransportGenerations.insert(generation)
        if retiredHookTrustTransportGenerations.count > 32,
           let oldest = retiredHookTrustTransportGenerations.min()
        {
            retiredHookTrustTransportGenerations.remove(oldest)
        }
        hookTrustSettlementStateLock.unlock()
    }

    func shouldSuppressHookTrustStreamEnd(transportGeneration: UInt64?) -> Bool {
        guard let transportGeneration else { return false }
        hookTrustSettlementStateLock.lock()
        defer { hookTrustSettlementStateLock.unlock() }
        return retiredHookTrustTransportGenerations.contains(transportGeneration)
    }

    func finishHookTrustTransportRecovery(succeeded: Bool) {
        hookTrustSettlementStateLock.lock()
        let generation = retiringHookTrustGeneration
        retiringHookTrustGeneration = nil
        hookTrustSettlementStateLock.unlock()
        guard let generation else { return }
        Self.logger.notice("Codex hook-trust settlement recovery finished; generation=\(generation, privacy: .public) succeeded=\(succeeded, privacy: .public)")
        #if DEBUG
            perfRecorder.event(
                "provider.codex.hookTrust.settlementRecoveryFinished",
                tabID: tabID,
                fields: [
                    "succeeded": String(succeeded),
                    "retiredTransportGeneration": String(generation)
                ]
            )
        #endif
    }

    static func isMissingFreshThreadResumeError(
        _ error: Error,
        threadID: String,
        rolloutPath: String?
    ) -> Bool {
        guard case let CodexAppServerClient.ClientError.requestFailed(failure) = error,
              failure.method == "thread/resume",
              failure.code == -32600
        else {
            return false
        }
        let normalized = failure.message
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedThreadID = threadID.lowercased()
        return normalized == "no rollout found for thread id \(normalizedThreadID)"
            || normalized == "thread not found: \(normalizedThreadID)"
            || normalized == "thread not loaded: \(normalizedThreadID)"
            || CodexAppServerClient.isMissingRolloutPathResolutionMessage(
                failure.message,
                expectedRolloutPath: rolloutPath
            )
    }

    func prepareHookTrustThreadBindingRestoration() async throws -> ThreadSnapshot {
        guard let binding = threadBindingContext,
              let priorReference = activeSessionReference,
              let priorThreadID = Self.nonEmptyString(priorReference.conversationID)
        else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }

        let skillExtraRoots = options.host.skillExtraRoots().map(\.standardizedFileURL.path)
        if !skillExtraRoots.isEmpty {
            _ = try await performRequest(
                method: "skills/extraRoots/set",
                params: ["extraRoots": skillExtraRoots],
                timeout: hookTrustWriteSettlementDeadline
            )
        }

        if binding.existing != nil {
            let policy = await options.host.resolveFeaturePolicy()
            let desiredMemoryMode: ThreadMemoryMode? = policy.memoriesEnabled.map { $0 ? .enabled : .disabled }
            if let desiredMemoryMode {
                try await setThreadMemoryMode(
                    desiredMemoryMode,
                    threadID: priorThreadID,
                    timeout: hookTrustWriteSettlementDeadline
                )
            }
        }

        // Armed scopes must re-detect effective collisions on the recovered transport before
        // re-binding, rather than trusting server names captured by the original start.
        if computerUseRequiresUserReview {
            try await inspectComputerUseEffectiveConfiguration()
        }
        let configOverrides = try await runtimeConfigOverrides()
        let result: [String: Any]
        var startedFreshReplacement = false
        do {
            result = try await requestThreadBinding(
                resumeThreadID: priorThreadID,
                existing: priorReference,
                baseInstructions: binding.baseInstructions,
                developerInstructions: binding.developerInstructions,
                model: binding.model,
                serviceTier: binding.serviceTier,
                configOverrides: configOverrides,
                timeout: hookTrustWriteSettlementDeadline
            )
        } catch {
            guard binding.existing == nil,
                  Self.isMissingFreshThreadResumeError(
                      error,
                      threadID: priorThreadID,
                      rolloutPath: priorReference.rolloutPath
                  )
            else {
                throw error
            }
            startedFreshReplacement = true
            Self.logger.notice("Codex hook-trust recovery could not resume the pre-turn thread; starting a fresh replacement thread")
            result = try await requestThreadBinding(
                resumeThreadID: nil,
                existing: nil,
                baseInstructions: binding.baseInstructions,
                developerInstructions: binding.developerInstructions,
                model: binding.model,
                serviceTier: binding.serviceTier,
                configOverrides: configOverrides,
                timeout: hookTrustWriteSettlementDeadline
            )
        }

        let snapshot = Self.parseThreadSnapshot(from: result, fallbackEffort: binding.reasoningEffort)
        guard Self.nonEmptyString(snapshot.conversationID) != nil else {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        if !startedFreshReplacement,
           snapshot.conversationID != priorThreadID
        {
            throw CodexAppServerClient.ClientError.invalidResponse
        }
        return snapshot
    }

    func recoverHookTrustTransportAfterUnsettledWrite() async throws {
        let retiredGeneration = currentRetiringHookTrustGeneration()
        retireInboundStreamTasks(transportGeneration: retiredGeneration)

        let race = CodexHookTrustRecoveryRace()
        let recoveryTask = Task { [weak self] in
            guard let self else {
                race.resolve(.failed(CodexAppServerClient.ClientError.invalidResponse))
                return
            }
            do {
                try await client.startIfNeeded(
                    initializationTimeout: hookTrustWriteSettlementDeadline
                )
                try await ensureInboundStreamsStartedForRecovery()
                let snapshot = try await prepareHookTrustThreadBindingRestoration()
                await hookTrustFaultInjection.threadRebindCommitPreparation?()
                let didCommit = try await eventHandlingMutex.withLock {
                    race.resolveSucceeded {
                        restoreThreadSnapshot(snapshot)
                    }
                }
                if didCommit {
                    recordAppliedThreadSnapshot(snapshot)
                }
            } catch {
                race.resolve(.failed(error))
            }
        }
        let timeoutTask = Task.detached { [deadline = hookTrustWriteSettlementDeadline] in
            try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
            guard !Task.isCancelled else { return }
            race.resolve(.deadline)
        }

        switch await race.wait() {
        case .succeeded:
            timeoutTask.cancel()
        case let .failed(error):
            timeoutTask.cancel()
            recoveryTask.cancel()
            retireAllInboundStreamTasks()
            await client.stop()
            throw error
        case .deadline:
            recoveryTask.cancel()
            retireAllInboundStreamTasks()
            await client.stop()
            throw CodexAppServerClient.ClientError.requestFailed(.init(
                method: "initialize",
                code: nil,
                message: "Hook-trust transport recovery timed out after \(hookTrustWriteSettlementDeadline)s",
                data: nil
            ))
        }
    }

    func currentRetiringHookTrustGeneration() -> UInt64? {
        hookTrustSettlementStateLock.lock()
        defer { hookTrustSettlementStateLock.unlock() }
        return retiringHookTrustGeneration
    }

    func performHookTrustTransportRecovery() async throws {
        var succeeded = false
        defer { finishHookTrustTransportRecovery(succeeded: succeeded) }
        if let settlementRecoveryExecutor = hookTrustFaultInjection.settlementRecoveryExecutor {
            try await settlementRecoveryExecutor()
        } else {
            try await recoverHookTrustTransportAfterUnsettledWrite()
        }
        succeeded = true
    }

    package func listHooksForCurrentWorkspace() async throws -> CodexHookInventory {
        let service = hookTrustService()
        #if DEBUG
            let lockWaitStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        do {
            return try await hookOperationMutex.withLock {
                #if DEBUG
                    perfRecorder.durationEvent(
                        "provider.codex.hookTrust.localLockWait",
                        startMS: lockWaitStartMS,
                        tabID: tabID
                    )
                #endif
                return try await service.listHooks()
            }
        } catch is CancellationError {
            throw CodexHookTrustError.cancelled
        } catch let error as CodexHookTrustError {
            throw error
        } catch {
            throw CodexHookTrustError.malformedListResponse
        }
    }

    package func trustHooksForCurrentWorkspace(
        expectedCandidates: [CodexHookTrustCandidate],
        expectedInventoryFingerprint: String
    ) async throws -> CodexHookInventory {
        let service = hookTrustService()
        #if DEBUG
            let localLockWaitStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        do {
            return try await hookOperationMutex.withLock {
                #if DEBUG
                    perfRecorder.durationEvent(
                        "provider.codex.hookTrust.localLockWait",
                        startMS: localLockWaitStartMS,
                        tabID: tabID
                    )
                    let globalLockWaitStartMS = perfRecorder.timestampMSIfEnabled()
                #endif
                return try await Self.hookTrustWriteMutex.withLock {
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "provider.codex.hookTrust.globalLockWait",
                            startMS: globalLockWaitStartMS,
                            tabID: tabID
                        )
                    #endif
                    return try await service.trustHooks(
                        expectedCandidates: expectedCandidates,
                        expectedInventoryFingerprint: expectedInventoryFingerprint
                    )
                }
            }
        } catch is CancellationError {
            throw CodexHookTrustError.cancelled
        } catch let error as CodexHookTrustError {
            throw error
        } catch {
            throw CodexHookTrustError.batchWriteFailed
        }
    }

    package func cleanupConversation(
        _ handle: ProviderConversationCleanupHandle,
        action: ProviderConversationCleanupAction
    ) async -> ProviderConversationCleanupOutcome {
        let cleanup = CodexConversationCleanupService(
            requestExecutor: { [weak self] method, params, timeout in
                guard let self else { throw CodexAppServerClient.ClientError.invalidResponse }
                return try await performRequest(method: method, params: params, timeout: timeout)
            },
            timeout: options.requestTimeout
        )
        return await cleanup.cleanup(handle, action: action)
    }

    package init(
        client: CodexAppServerClient,
        runID: UUID,
        tabID: UUID,
        windowID: Int,
        workspacePaths: CodexRuntimeWorkspacePaths,
        options: Options,
        clientShutdownBehavior: ClientShutdownBehavior = .none,
        expectedMCPClientName: String? = nil,
        requestExecutor: (@Sendable (String, [String: Any]?, TimeInterval?) async throws -> [String: Any])? = nil,
        serverRequestResponseExecutor: (@Sendable (CodexServerRequestReceipt, [String: Any]) async throws -> Void)? = nil,
        hookTrustFaultInjection: HookTrustFaultInjection = .init(),
        codexPerfRecorder: any CodexSessionPerfRecording = NoopCodexSessionPerfRecorder()
    ) {
        self.client = client
        self.runID = runID
        self.tabID = tabID
        self.windowID = windowID
        self.workspacePaths = workspacePaths
        self.options = options
        self.clientShutdownBehavior = clientShutdownBehavior
        self.expectedMCPClientName = expectedMCPClientName
        self.requestExecutor = requestExecutor
        self.serverRequestResponseExecutor = serverRequestResponseExecutor
        self.hookTrustFaultInjection = hookTrustFaultInjection
        perfRecorder = codexPerfRecorder
        rawEventFileLoggingEnabled = Self.isRawEventFileLoggingEnabled()
        rawEventLogFileURL = nil
        rawEventLogFileThreadID = nil
        var continuationRef: AsyncStream<Event>.Continuation?
        let stream = AsyncStream<Event> { continuation in
            continuationRef = continuation
        }
        eventsStream = stream
        eventsContinuation = continuationRef
    }

    deinit {
        inboundStreamTaskLock.lock()
        let notificationTask = notificationTask?.task
        let serverRequestTask = serverRequestTask?.task
        inboundStreamTaskLock.unlock()
        notificationTask?.cancel()
        serverRequestTask?.cancel()
        finishEventsStreamIfNeeded()

        let client = client
        let shouldClearExpectedPID = expectedMCPClientName != nil
        let shouldStopClient = clientShutdownBehavior == .stopOnShutdown
        // An explicit shutdown keeps self alive until its client cleanup has completed.
        // Only controllers never handed to that owner need the deinit fallback.
        if shutdownTask == nil, shouldClearExpectedPID || shouldStopClient {
            Task.detached {
                if shouldClearExpectedPID {
                    await client.clearExpectedAgentPIDRegistration()
                }
                if shouldStopClient {
                    await client.stop()
                }
            }
        }
    }

    package func withEventsStateLock<T>(_ body: () -> T) -> T {
        eventsContinuationLock.lock()
        defer { eventsContinuationLock.unlock() }
        return body()
    }

    func withEventsContinuation<T>(
        _ body: (inout AsyncStream<Event>.Continuation?) -> T
    ) -> T {
        withEventsStateLock {
            body(&eventsContinuation)
        }
    }

    func currentEventsContinuation() -> AsyncStream<Event>.Continuation? {
        withEventsContinuation { $0 }
    }

    func finishEventsStreamIfNeeded() {
        let continuation = withEventsContinuation { continuation in
            let activeContinuation = continuation
            continuation = nil
            return activeContinuation
        }
        continuation?.finish()
    }

    func prepareForStartOrResume() throws {
        var lifecycleError: CodexSessionControllerError?
        withEventsStateLock {
            switch lifecycleState {
            case .fresh:
                lifecycleState = .binding
            case .binding:
                lifecycleError = .invalidLifecycleState("already starting")
            case .active:
                lifecycleError = .invalidLifecycleState("already active")
            case .shuttingDown:
                lifecycleError = .invalidLifecycleState("shutting down")
            case .terminated:
                lifecycleError = .invalidLifecycleState("terminated")
            }
        }
        if let lifecycleError {
            throw lifecycleError
        }
    }

    func markStartOrResumeSucceeded() throws {
        var lifecycleError: CodexSessionControllerError?
        withEventsStateLock {
            switch lifecycleState {
            case .binding:
                lifecycleState = .active
            case .fresh:
                lifecycleError = .invalidLifecycleState("not binding")
            case .active:
                lifecycleError = .invalidLifecycleState("already active")
            case .shuttingDown:
                lifecycleError = .invalidLifecycleState("shutting down")
            case .terminated:
                lifecycleError = .invalidLifecycleState("terminated")
            }
        }
        if let lifecycleError {
            throw lifecycleError
        }
    }

    func markStartOrResumeFailed() {
        withEventsStateLock {
            if lifecycleState == .binding {
                lifecycleState = .fresh
            }
        }
    }

    func ensureBindingCanComplete() throws {
        var lifecycleError: CodexSessionControllerError?
        withEventsStateLock {
            switch lifecycleState {
            case .binding:
                break
            case .fresh:
                lifecycleError = .invalidLifecycleState("not binding")
            case .active:
                lifecycleError = .invalidLifecycleState("already active")
            case .shuttingDown:
                lifecycleError = .invalidLifecycleState("shutting down")
            case .terminated:
                lifecycleError = .invalidLifecycleState("terminated")
            }
        }
        if let lifecycleError {
            throw lifecycleError
        }
    }

    static func isRawEventFileLoggingEnabled() -> Bool {
        false
    }

    static func normalizedThreadIdentifier(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "unknown-thread" }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let scalars = trimmed.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(scalar) : "_"
        }
        let normalized = String(scalars)
        return normalized.isEmpty ? "unknown-thread" : normalized
    }

    static func makeRawEventLogFileURL(
        executionDirectory: String?,
        threadID: String,
        overridePath: String?,
        temporaryRootURL: URL
    ) -> URL? {
        let trimmedOverridePath = overridePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseDirectory: URL = {
            if let trimmedOverridePath, !trimmedOverridePath.isEmpty {
                let expanded = NSString(string: trimmedOverridePath).expandingTildeInPath
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
            if let executionDirectory = executionDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
               !executionDirectory.isEmpty
            {
                return URL(fileURLWithPath: executionDirectory, isDirectory: true)
                    .appendingPathComponent(".codexlogs", isDirectory: true)
            }
            return temporaryRootURL
                .appendingPathComponent(".codexlogs", isDirectory: true)
        }()
        do {
            try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let timestampFormatter = DateFormatter()
        timestampFormatter.locale = Locale(identifier: "en_US_POSIX")
        timestampFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        timestampFormatter.dateFormat = "yyyyMMdd-HHmmss"
        let timestamp = timestampFormatter.string(from: Date())
        let fileName = "codex-thread-\(threadID)-\(timestamp).jsonl"
        return baseDirectory.appendingPathComponent(fileName)
    }

    func ensureRawEventLogFileReadyIfNeeded() {
        guard rawEventFileLoggingEnabled else { return }
        let threadIdentifier = Self.normalizedThreadIdentifier(threadID)
        if rawEventLogFileURL != nil, rawEventLogFileThreadID == threadIdentifier {
            return
        }
        guard let fileURL = Self.makeRawEventLogFileURL(
            executionDirectory: workspacePaths.executionDirectory,
            threadID: threadIdentifier,
            overridePath: options.host.rawEventLogFilePathOverride,
            temporaryRootURL: options.host.temporaryRootURL()
        ) else {
            return
        }
        rawEventLogFileURL = fileURL
        rawEventLogFileThreadID = threadIdentifier
        hasWrittenRawEventLogHeader = false
        options.host.recordLastRawEventLogPath(fileURL.path)
        logCodexDebug("[CodexNativeController] raw-event-log path=\(fileURL.path)")
    }

    func appendRawEventLogRecord(_ record: [String: Any]) {
        guard rawEventFileLoggingEnabled else { return }
        ensureRawEventLogFileReadyIfNeeded()
        guard let rawEventLogFileURL else { return }
        guard JSONSerialization.isValidJSONObject(record),
              let data = try? JSONSerialization.data(withJSONObject: record, options: []),
              var line = String(data: data, encoding: .utf8)
        else {
            return
        }
        line.append("\n")
        if !FileManager.default.fileExists(atPath: rawEventLogFileURL.path) {
            _ = FileManager.default.createFile(atPath: rawEventLogFileURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: rawEventLogFileURL) else { return }
        do {
            try handle.seekToEnd()
            if let lineData = line.data(using: .utf8) {
                handle.write(lineData)
            }
            try handle.close()
        } catch {
            try? handle.close()
        }
    }

    func writeRawEventLogRecord(
        kind: String,
        method: String? = nil,
        payload: Any? = nil
    ) {
        guard rawEventFileLoggingEnabled else { return }
        ensureRawEventLogFileReadyIfNeeded()
        guard rawEventLogFileURL != nil else { return }
        if !hasWrittenRawEventLogHeader {
            hasWrittenRawEventLogHeader = true
            appendRawEventLogRecord([
                "kind": "session.header",
                "timestamp": Self.rawEventTimestampFormatter.string(from: Date()),
                "runID": runID.uuidString,
                "tabID": tabID.uuidString,
                "threadID": threadID ?? "",
                "workspacePath": workspacePaths.executionDirectory ?? ""
            ])
        }
        var record: [String: Any] = [
            "kind": kind,
            "timestamp": Self.rawEventTimestampFormatter.string(from: Date()),
            "runID": runID.uuidString,
            "tabID": tabID.uuidString,
            "threadID": threadID ?? "",
            "turnID": routingCurrentTurnID ?? ""
        ]
        if let method {
            record["method"] = method
        }
        if let payload {
            if JSONSerialization.isValidJSONObject(payload) {
                record["payload"] = payload
            } else {
                record["payloadDescription"] = String(describing: payload)
            }
        }
        appendRawEventLogRecord(record)
    }
}
