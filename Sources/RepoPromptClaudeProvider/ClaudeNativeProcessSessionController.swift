import Darwin
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess
import RepoPromptProviderQuota

package final actor ClaudeNativeProcessSessionController: NativeAgentRuntimeControlling {
    private static let rawEventTimestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    package typealias TurnStatus = NativeAgentRuntimeTurnStatus
    package typealias RuntimeInitStatus = NativeAgentRuntimeRuntimeInitStatus
    package typealias Event = NativeAgentRuntimeEvent
    package typealias SessionRef = NativeAgentRuntimeSessionRef
    package typealias InterruptOutcome = NativeAgentRuntimeInterruptOutcome
    package typealias ControllerError = NativeAgentRuntimeControllerError

    private struct PermissionIntent {
        var revision: UInt64 = 0
        var policy: NativeAgentRuntimePermissionPolicy
    }

    private let permissionIntent: OSAllocatedUnfairLock<PermissionIntent>
    private var appliedPermissionRevision: UInt64 = 0
    private var appliedPermissionMode: String
    private var permissionTransition: Task<Bool, Never>?
    private var sessionAllowedToolNames: Set<String> = []

    private struct PendingPermissionRequest {
        let requestID: String
        let request: [String: Any]
        let permissionRevision: UInt64
    }

    private struct LaunchEnvironmentSignature: Equatable {
        let environmentOverrides: [String: String]
        let removedEnvironmentKeys: Set<String>
        let backend: ClaudeCompatiblePluginBackendID?

        init(_ launchEnvironment: ClaudeCompatiblePluginLaunchEnvironment) {
            environmentOverrides = launchEnvironment.environmentOverrides
            removedEnvironmentKeys = launchEnvironment.removedEnvironmentKeys
            backend = launchEnvironment.backendID
        }
    }

    private let runID: UUID
    private let tabID: UUID
    private let windowID: Int
    private let workspacePath: String?
    private let config: ClaudeCodeAgentConfig
    private let environmentResolver: any ClaudeCodeLaunchEnvironmentResolving
    private let host: any ClaudeNativeSessionHosting
    private let rawEventFileLoggingEnabled: Bool
    private var rawEventLogFileURL: URL?
    private var rawEventLogFileSessionID: String?
    private var hasWrittenRawEventLogHeader = false

    private var process: SpawnedProcess?
    private var processExitObserver: ChildProcessExitObserver?
    /// Captured for one process launch; cleanup never asks for a run's latest registrar.
    package struct ExpectedAgentPIDRegistrar {
        package let register: @Sendable (pid_t, String, UUID) async -> Void
        package let clear: @Sendable (pid_t, String, UUID) async -> Void

        package init(
            register: @escaping @Sendable (pid_t, String, UUID) async -> Void,
            clear: @escaping @Sendable (pid_t, String, UUID) async -> Void
        ) {
            self.register = register
            self.clear = clear
        }
    }

    private struct ExpectedAgentPIDRegistration {
        let id = UUID()
        let pid: pid_t
        let clientName: String
        let registrar: ExpectedAgentPIDRegistrar
        let registration: Task<Void, Never>
        var cleanup: Task<Void, Never>?
    }

    private var registeredExpectedAgentPID: ExpectedAgentPIDRegistration?
    private var shutdownTask: Task<Void, Never>?
    private var stdoutFramer = LineFramer()
    private var stderrTail = Data()
    private var stdoutChunkChannel: FileHandleChunkChannel?
    private var stderrChunkChannel: FileHandleChunkChannel?
    private var stdoutConsumerTask: Task<Void, Never>?
    private var stderrConsumerTask: Task<Void, Never>?
    private var configLease: (any ClaudeNativeConfigLease)?
    private var configURL: URL? {
        configLease?.url
    }

    private struct ConfigurationSelection: Equatable {
        let model: String?
        let effortLevel: ClaudeCodeEffortLevel?
    }

    private var initialFlagSettingsRequest: [String: Any]?
    private var requestedConfiguration: ConfigurationSelection?
    private var storedFlagSettingsIntentGeneration: UInt64 = 0
    private var latestFlagSettingsIntentGeneration: UInt64 = 0
    private var configurationLifetime = UUID()
    private var appliedConfigurationProof: NativeAgentRuntimeConfigurationProof?
    #if DEBUG
        private var configurationTestControlRequest: (@Sendable ([String: Any]) async throws -> [String: Any])?
        private var configurationTestWrite: (@Sendable (Data) throws -> Void)?
        private var configurationTestInputClosed = false
        private var configurationTestBeforeApplicationErrorReturn: (@Sendable () async -> Void)?
        private var configurationTestBeforeProofSend: (@Sendable () async -> Void)?
        private var configurationTestBeforeShutdownCompletion: (@Sendable () async -> Void)?
    #endif
    private var activeLaunchEnvironmentSignature: LaunchEnvironmentSignature?
    private var launchAutoCompactWindowTokens: Int?
    private var flagSettingsRequestGeneration: UInt64 = 0
    private var hasCompletedInitialFlagSettings = false
    private var isInitialized = false
    private var isShuttingDown = false
    private var idleRetirement = AgentIdleRetirement()
    private var nextControlRequestID = 1
    private var pendingControlRequests: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var pendingControlRequestTimeoutTasks: [String: Task<Void, Never>] = [:]
    // App response receipts are incarnation-specific; native request IDs may be reused.
    private var pendingPermissionRequests: [String: PendingPermissionRequest] = [:]
    private var permissionReceiptByNativeID: [String: String] = [:]
    private var translator: ClaudeSDKNDJSONTranslator
    private var sessionID: String?
    private var turnInFlight: Bool {
        correlation.hasOutstanding || correlation.providerTurnID != nil || !deferredCompletions.isEmpty
    }

    private var correlation = ClaudeNativeTurnCorrelation()
    private var correlationFailed = false
    private var turnWasInterrupted = false
    private var isolatedCompactInput: (id: UUID, conversation: String)?

    private enum HookRejectionWitness: Equatable {
        case started(UUID)
        case completed(UUID)
    }

    private var hookRejectionWitness: HookRejectionWitness?
    private var cooperativeInputIDs: Set<UUID> = []

    // MARK: - Authoritative lifecycle (session_state_changed)

    /// True once the provider has emitted at least one `session_state_changed` event in this
    /// controller's lifetime.  When true, turn completion defers until `idle` (or a fallback
    /// timeout) rather than completing immediately on `result/message_stop`.
    private var observedSessionStateChangedEvents = false
    private var compactReceipt: ClaudeNativeCompactReceipt?

    private struct DeferredCompletion {
        let executionID: UUID
        let inputIDs: [UUID]
        let status: TurnStatus
        var keyed = false
    }

    /// Targets are resolved at result receipt, never paired with later sends at idle.
    private var deferredCompletions: [DeferredCompletion] = []

    /// Fallback task that fires when `idle` does not arrive within the expected window.
    private var authoritativeIdleFallbackTask: Task<Void, Never>?

    /// Generation token for the active fallback task. Stale tasks compare their token
    /// against this and no-op if they don't match (prevents race between cancel + reschedule).
    private var authoritativeIdleFallbackGeneration: UInt64 = 0

    /// Timeout before falling back to completing a turn without `idle`.
    private let authoritativeTurnIdleFallbackSeconds: TimeInterval

    // MARK: - Runtime init aggregation

    /// Parsed initialize response snapshot, stored after `initializeIfNeeded` succeeds.
    private var initializeResponseSnapshot: RuntimeInitStatus.InitializeResponseSnapshot?

    /// Tools list from the most recent `system/init` stream payload.
    private var latestRuntimeInitTools: [String] = []

    /// MCP server statuses from the most recent `system/init` stream payload.
    private var latestRuntimeInitMcpServerStatuses: [String: String] = [:]

    /// The last emitted runtime init status, used to deduplicate emissions.
    private var lastEmittedRuntimeInitStatus: RuntimeInitStatus?

    #if DEBUG
        private var decodeSkippedWarningCount = 0
    #endif

    private var eventsContinuation: AsyncStream<Event>.Continuation?
    private var eventsStream: AsyncStream<Event>
    private var eventsGeneration: UInt64 = 1

    package var eventStreamSnapshot: (generation: UInt64, stream: AsyncStream<Event>) {
        (eventsGeneration, eventsStream)
    }

    package var events: AsyncStream<Event> {
        eventsStream
    }

    package var hasActiveSession: Bool {
        #if DEBUG
            if configurationTestWrite != nil { return true }
        #endif
        return process != nil
    }

    deinit {
        performSynchronousDeinitCleanup()
    }

    /// Last-resort process cleanup for controller deallocation.
    ///
    /// Normal owners must call async `shutdown()`, which can reap the process and
    /// clear expected PID registrations. `deinit` cannot await that path, so this
    /// method closes the pipes and transfers cleanup to the original exit observer.
    private func performSynchronousDeinitCleanup() {
        finishEventsStreamIfNeeded()
        closeOutputChannelsAndInput()

        if let process, let observer = processExitObserver {
            let group = process.processGroupID
            Task.detached(priority: .utility) {
                await ProcessTermination.terminateObservedProcessFamily(observer: observer, processGroupID: group)
            }
        }

        scheduleExpectedAgentPIDDeinitClearIfNeeded()
    }

    private func closeOutputChannelsAndInput() {
        #if DEBUG
            configurationTestInputClosed = true
        #endif
        stdoutConsumerTask?.cancel()
        stderrConsumerTask?.cancel()
        stdoutChunkChannel?.close()
        stderrChunkChannel?.close()

        stdoutChunkChannel = nil
        stderrChunkChannel = nil
        stdoutConsumerTask = nil
        stderrConsumerTask = nil

        process?.stdin?.closeFile()
    }

    /// Clears MCP expected-agent PID registration when async `shutdown()` did not run.
    private func scheduleExpectedAgentPIDDeinitClearIfNeeded() {
        guard let origin = registeredExpectedAgentPID else { return }
        let runID = runID
        Task {
            if let cleanup = origin.cleanup {
                await cleanup.value
            } else {
                await origin.registration.value
                await origin.registrar.clear(origin.pid, origin.clientName, runID)
            }
        }
    }

    package var hasTurnInFlight: Bool {
        turnInFlight
    }

    package func claimIdleRetirement() async -> (claim: AgentIdleRetirement.Claim, sessionID: String?)? {
        guard isInitialized, !turnInFlight, !isShuttingDown, pendingControlRequests.isEmpty,
              pendingPermissionRequests.isEmpty, let claim = idleRetirement.claim() else { return nil }
        return (claim, sessionID)
    }

    package var supportsCooperativeSteering: Bool {
        hasActiveSession && isInitialized && !isShuttingDown && !correlationFailed && correlation.supportsCooperativeSteering
    }

    #if DEBUG
        private func reasoningDebug(_ message: @autoclosure () -> String) {
            guard host.isReasoningExtractionEnabled() else { return }
            let line = "[ClaudeReasoningDebug][Controller] run=\(runID.uuidString) tab=\(tabID.uuidString) \(message())"
            print(line)
            host.appendReasoningDebug(line)
        }
    #else
        private func reasoningDebug(_ message: @autoclosure () -> String) {}
    #endif

    private func reasoningDebugSnippet(_ text: String, limit: Int = 160) -> String {
        text
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(limit)
            .description
    }

    package init(
        host: any ClaudeNativeSessionHosting,
        runID: UUID,
        tabID: UUID,
        windowID: Int,
        workspacePath: String?,
        config: ClaudeCodeAgentConfig,
        environmentResolver: any ClaudeCodeLaunchEnvironmentResolving,
        authoritativeTurnIdleFallbackSeconds: TimeInterval = 1.0,
        allowsSessionToolGrants: Bool = true
    ) {
        self.host = host
        self.runID = runID
        self.tabID = tabID
        self.windowID = windowID
        self.workspacePath = workspacePath
        self.config = config
        appliedPermissionMode = config.permissionMode
        permissionIntent = OSAllocatedUnfairLock(initialState: PermissionIntent(
            policy: .init(mode: config.permissionMode, allowsSessionToolGrants: allowsSessionToolGrants)
        ))
        self.environmentResolver = environmentResolver
        self.authoritativeTurnIdleFallbackSeconds = authoritativeTurnIdleFallbackSeconds
        rawEventFileLoggingEnabled = host.isRawEventFileLoggingEnabled()
        rawEventLogFileURL = nil
        rawEventLogFileSessionID = nil
        translator = ClaudeSDKNDJSONTranslator(enableDebugLogging: config.enableDebugLogging) { name in
            host.isRepoPromptToolName(name)
        }
        let stream = Self.makeEventsStream()
        eventsStream = stream.stream
        eventsContinuation = stream.continuation
    }

    package func ensureEventsStreamReady() {
        guard eventsContinuation == nil else { return }
        eventsGeneration &+= 1
        let stream = Self.makeEventsStream()
        eventsStream = stream.stream
        eventsContinuation = stream.continuation
    }

    /// Finish the old events stream and create a fresh one.  Call this when starting a new
    /// run after a previous run was cancelled, to discard any buffered stale events and to
    /// avoid reusing an AsyncStream whose iterator may have been poisoned by task cancellation.
    package func resetEventsStreamForNewRun() {
        eventsContinuation?.finish()
        eventsContinuation = nil
        eventsGeneration &+= 1
        let stream = Self.makeEventsStream()
        eventsStream = stream.stream
        eventsContinuation = stream.continuation
    }

    package func startOrResume(
        existingSessionID: String?,
        model: String?,
        effortLevel: ClaudeCodeEffortLevel? = nil,
        systemPromptOverride: String? = nil
    ) async throws -> SessionRef {
        try await startOrResume(
            existingSessionID: existingSessionID, model: model, effortLevel: effortLevel,
            systemPromptOverride: systemPromptOverride, expectedAgentPIDRegistrar: nil
        )
    }

    package func startOrResume(
        existingSessionID: String?,
        model: String?,
        effortLevel: ClaudeCodeEffortLevel?,
        systemPromptOverride: String?,
        expectedAgentPIDRegistrar: ExpectedAgentPIDRegistrar?
    ) async throws -> SessionRef {
        guard idleRetirement.admitWork() else { throw ControllerError.processNotRunning }
        if let shutdownTask {
            await shutdownTask.value
            try Task.checkCancellation()
            self.shutdownTask = nil
        }
        if hasActiveSession, isInitialized {
            return SessionRef(sessionID: sessionID)
        }

        #if DEBUG
            // Keep the real start/initialize/flag pipeline while replacing only process launch.
            if configurationTestWrite != nil {
                let resolved = try await resolveLaunchFlagSettings(model: model, effortLevel: effortLevel)
                storeFlagSettingsRequest(resolved.request, selection: .init(
                    model: model,
                    effortLevel: resolvedEffortLevel(model: model, suppliedEffortLevel: effortLevel, fallbackEffortLevel: config.effortLevel)
                ))
                try await initializeIfNeeded(systemPromptOverride: systemPromptOverride)
                return SessionRef(sessionID: sessionID)
            }
        #endif

        if process == nil {
            try ProviderProcessLaunchPolicy.check()
        }
        ensureEventsStreamReady()
        isShuttingDown = false
        ensureRawEventLogFileReadyIfNeeded(sessionIDHint: existingSessionID ?? sessionID)
        writeRawEventLogRecord(
            kind: "session.startOrResume",
            payload: [
                "existingSessionID": existingSessionID ?? NSNull(),
                "model": model ?? NSNull(),
                "effortLevel": effortLevel?.rawValue ?? NSNull(),
                "hasSystemPromptOverride": systemPromptOverride != nil
            ] as [String: Any]
        )
        do {
            try await prepareRuntimeIfNeeded()
            guard !isShuttingDown else { throw ControllerError.processNotRunning }
            try await startProcessIfNeeded(existingSessionID: existingSessionID, model: model, effortLevel: effortLevel, expectedAgentPIDRegistrar: expectedAgentPIDRegistrar)
            guard !isShuttingDown else { throw ControllerError.processNotRunning }
            try await initializeIfNeeded(systemPromptOverride: systemPromptOverride)
            return SessionRef(sessionID: sessionID)
        } catch {
            if process != nil || configURL != nil {
                await shutdown()
            }
            throw error
        }
    }

    package func currentSessionRef() async -> SessionRef {
        SessionRef(sessionID: sessionID)
    }

    package func availableSlashCommands() async -> [RuntimeInitStatus.InitializeResponseSnapshot.Command] {
        guard hasActiveSession, !isShuttingDown else { return [] }
        return initializeResponseSnapshot?.commands ?? []
    }

    package func applyModelAndEffort(model: String?, effortLevel: ClaudeCodeEffortLevel?) async throws {
        do {
            guard try await applyModelAndEffortForTurn(model: model, effortLevel: effortLevel, replacingFailure: nil) == .applied else {
                throw ControllerError.invalidControlResponse("Flag settings application was superseded")
            }
        } catch let failure as NativeAgentRuntimeConfigurationFailure {
            // Live picker updates retain the existing, unwrapped error contract.
            throw failure.underlyingError
        }
    }

    package func applyModelAndEffortForTurn(
        model: String?, effortLevel: ClaudeCodeEffortLevel?, replacingFailure: NativeAgentRuntimeConfigurationFailure?
    ) async throws -> NativeAgentRuntimeTurnConfigurationOutcome {
        switch try await applyConfiguration(model: model, effortLevel: effortLevel, replacingFailure: replacingFailure) {
        case .applied: .applied
        case .appliedButSuperseded: .appliedButSuperseded
        case .superseded: .superseded
        case .notReady: hasActiveSession && !isShuttingDown ? .applied : .superseded
        }
    }

    package func applyModelAndEffortWithProof(
        model: String?,
        effortLevel: ClaudeCodeEffortLevel?
    ) async throws -> NativeAgentRuntimeConfigurationApplication {
        try await applyConfiguration(model: model, effortLevel: effortLevel, replacingFailure: nil)
    }

    package func applyModelAndEffortWithProof(
        model: String?, effortLevel: ClaudeCodeEffortLevel?, replacingFailure: NativeAgentRuntimeConfigurationFailure
    ) async throws -> NativeAgentRuntimeConfigurationApplication {
        try await applyConfiguration(model: model, effortLevel: effortLevel, replacingFailure: replacingFailure)
    }

    private func applyConfiguration(
        model: String?, effortLevel: ClaudeCodeEffortLevel?, replacingFailure: NativeAgentRuntimeConfigurationFailure?
    ) async throws -> NativeAgentRuntimeConfigurationApplication {
        if let failure = replacingFailure {
            guard failure.lifetime == configurationLifetime,
                  failure.intentGeneration == latestFlagSettingsIntentGeneration,
                  failure.requestGeneration == flagSettingsRequestGeneration
            else { return .superseded }
        }
        // No suspension between failure-token validation and consuming its intent.
        let selection = ConfigurationSelection(
            model: model,
            effortLevel: resolvedEffortLevel(model: model, suppliedEffortLevel: effortLevel, fallbackEffortLevel: config.effortLevel)
        )
        if hasActiveSession, isInitialized, !isShuttingDown,
           requestedConfiguration == selection, let proof = appliedConfigurationProof,
           proof.lifetime == configurationLifetime,
           proof.intentGeneration == latestFlagSettingsIntentGeneration,
           proof.requestGeneration == flagSettingsRequestGeneration
        {
            return .applied(proof)
        }
        // A changed desired configuration invalidates prior proof before resolution suspends.
        latestFlagSettingsIntentGeneration &+= 1
        appliedConfigurationProof = nil
        let intentGeneration = latestFlagSettingsIntentGeneration
        let lifetime = configurationLifetime
        var requestGeneration = flagSettingsRequestGeneration
        guard hasActiveSession, !isShuttingDown else { return .notReady }
        do {
            let resolved = try await resolveLaunchFlagSettings(model: model, effortLevel: effortLevel)
            guard lifetime == configurationLifetime,
                  intentGeneration == latestFlagSettingsIntentGeneration
            else { return .superseded }
            guard hasActiveSession, !isShuttingDown else { return .notReady }
            if liveFlagSettingsRequiresProcessRestart(for: resolved.launchEnvironment) {
                writeRawEventLogRecord(kind: "session.flagSettingsDeferred", payload: [
                    "reason": "launch_environment_changed",
                    "model": model ?? NSNull()
                ] as [String: Any])
                throw ControllerError.liveModelSwitchRequiresRestart
            }
            storeFlagSettingsRequest(resolved.request, selection: selection)
            requestGeneration = flagSettingsRequestGeneration

            guard isInitialized || hasCompletedInitialFlagSettings else {
                writeRawEventLogRecord(kind: "session.flagSettingsPending", payload: [
                    "settings": resolved.request?["settings"] ?? NSNull()
                ] as [String: Any])
                return .notReady
            }
            if let request = resolved.request {
                let flagSettingsResult = try await sendControlRequest(request: request, timeoutSeconds: 5.0)
                writeRawEventLogRecord(kind: "session.flagSettingsApplied", payload: [
                    "settings": request["settings"] ?? NSNull(),
                    "response": flagSettingsResult,
                    "source": "live_update"
                ] as [String: Any])
            }
            guard lifetime == configurationLifetime else { return .superseded }
            guard hasActiveSession, isInitialized, !isShuttingDown else { return .notReady }
            if resolved.request != nil { appliedConfigurationProof = nil }
            guard intentGeneration == latestFlagSettingsIntentGeneration,
                  requestGeneration == flagSettingsRequestGeneration
            else { return resolved.request == nil ? .superseded : .appliedButSuperseded }
            // A nil request proves only a ready no-override policy, not a reset to a concrete model.
            let proof = NativeAgentRuntimeConfigurationProof(
                lifetime: lifetime, intentGeneration: intentGeneration, requestGeneration: requestGeneration
            )
            appliedConfigurationProof = proof
            return .applied(proof)
        } catch {
            // Resolver and ACK errors can arrive after a newer intent, even with identical
            // values. Such an error cannot authorize the old turn's optional Auto fallback.
            guard lifetime == configurationLifetime,
                  intentGeneration == latestFlagSettingsIntentGeneration,
                  requestGeneration == flagSettingsRequestGeneration
            else { return .superseded }
            let failure = NativeAgentRuntimeConfigurationFailure(
                underlyingError: error, lifetime: lifetime,
                intentGeneration: intentGeneration, requestGeneration: requestGeneration
            )
            #if DEBUG
                await configurationTestBeforeApplicationErrorReturn?()
            #endif
            throw failure
        }
    }

    package func sendUserMessage(_ text: String, configuration: NativeAgentRuntimeConfigurationProof) async throws -> UUID {
        try await sendUserMessage(text, configuration: configuration, delivery: .standard)
    }

    package func sendUserMessage(
        _ text: String,
        configuration: NativeAgentRuntimeConfigurationProof,
        delivery: NativeAgentRuntimeUserMessageDelivery
    ) async throws -> UUID {
        #if DEBUG
            await configurationTestBeforeProofSend?()
        #endif
        guard !Task.isCancelled else { throw ControllerError.cancelledBeforeWrite }
        guard hasActiveSession, isInitialized, !isShuttingDown,
              configuration == appliedConfigurationProof,
              configuration.lifetime == configurationLifetime,
              configuration.intentGeneration == latestFlagSettingsIntentGeneration,
              configuration.requestGeneration == flagSettingsRequestGeneration
        else { throw ControllerError.configurationNotCurrent }
        if delivery == .cooperativeNext {
            guard !correlationFailed, correlation.supportsCooperativeSteering else {
                throw ControllerError.cooperativeSteeringUnsupported
            }
        }
        // No suspension between the receipt/capability check and the physical stdin write.
        return try writeUserMessage(text, delivery: delivery)
    }

    @discardableResult
    package func sendUserMessage(_ text: String) async throws -> UUID {
        try writeUserMessage(text)
    }

    package func sendIsolatedCompact(expectedConversation: String) async throws -> UUID {
        guard !Task.isCancelled else { throw ControllerError.cancelledBeforeWrite }
        guard isInitialized, !isShuttingDown, sessionID == expectedConversation, !turnInFlight else {
            throw ControllerError.configurationNotCurrent
        }
        return try writeUserMessage("/compact", isolatedCompactConversation: expectedConversation)
    }

    package func compactContext(expectedConversationID: String) async throws -> UUID {
        guard !Task.isCancelled else { throw ControllerError.cancelledBeforeWrite }
        guard isInitialized, !isShuttingDown, sessionID == expectedConversationID, !turnInFlight else {
            throw ControllerError.configurationNotCurrent
        }
        return try writeUserMessage("/compact")
    }

    private func writeUserMessage(
        _ text: String,
        delivery: NativeAgentRuntimeUserMessageDelivery = .standard,
        isolatedCompactConversation: String? = nil
    ) throws -> UUID {
        // Only these guards prove no write occurred. A transport error from sendLine can be ambiguous.
        guard hasActiveSession, !correlationFailed, !isShuttingDown, idleRetirement.admitWork(),
              permissionIntent.withLock({ $0.revision }) == appliedPermissionRevision
        else {
            throw ControllerError.configurationNotCurrent
        }
        let id = UUID()
        let payload = try ClaudeSDKProtocolCodec.encodeUserMessage(
            text: text,
            sessionID: sessionID,
            uuid: id,
            delivery: delivery
        )
        compactReceipt = nil
        let compactConversation = text == "/compact" && !correlation.hasOutstanding
            && correlation.providerTurnID == nil && deferredCompletions.isEmpty ? sessionID : nil
        try sendLine(payload)
        correlation.register(id)
        if delivery == .cooperativeNext {
            cooperativeInputIDs.insert(id)
        }
        isolatedCompactInput = isolatedCompactConversation.map { (id, $0) }
        if let compactConversation {
            compactReceipt = .init(conversationID: compactConversation, turnID: id)
        }
        return id
    }

    package func interruptTurn(reason: String) async -> InterruptOutcome {
        guard process != nil else { return .failed }
        return await interruptRunningTurn(reason: reason)
    }

    private func interruptRunningTurn(reason: String) async -> InterruptOutcome {
        guard correlation.hasOutstanding || correlation.providerTurnID != nil else { return .noTurnInFlight }
        let target = correlation.enabled ? correlation.beginInterrupt() : nil
        do {
            // Wait for interrupt control-response ACK to confirm Claude received the interrupt.
            _ = try await sendControlRequest(
                request: ["subtype": "interrupt", "reason": reason],
                timeoutSeconds: 1.5
            )
            guard hasActiveSession, isInitialized, !isShuttingDown else { return .failed }
            if let target {
                guard correlation.isInterruptPending(target) else { return .noTurnInFlight }
                correlation.acknowledgeInterrupt(target)
            }
            if target == nil, !correlation.enabled { turnWasInterrupted = true }
            writeRawEventLogRecord(kind: "turn.interrupted", payload: [
                "reason": reason
            ] as [String: Any])
            return .acknowledged
        } catch let controllerError as ControllerError {
            guard hasActiveSession, isInitialized, !isShuttingDown else { return .failed }
            if let target {
                guard correlation.isInterruptPending(target) else { return .noTurnInFlight }
                correlation.abandonInterrupt(target)
            }
            if case .controlRequestTimedOut = controllerError {
                writeRawEventLogRecord(kind: "turn.interrupt.timedOut", payload: [
                    "reason": reason
                ] as [String: Any])
                return .timedOut
            }
            writeRawEventLogRecord(kind: "turn.interrupt.failed", payload: [
                "reason": reason,
                "error": controllerError.localizedDescription
            ] as [String: Any])
            return .failed
        } catch {
            guard hasActiveSession, isInitialized, !isShuttingDown else { return .failed }
            if let target {
                guard correlation.isInterruptPending(target) else { return .noTurnInFlight }
                correlation.abandonInterrupt(target)
            }
            writeRawEventLogRecord(kind: "turn.interrupt.failed", payload: [
                "reason": reason,
                "error": error.localizedDescription
            ] as [String: Any])
            return .failed
        }
    }

    package nonisolated func stagePermissionPolicy(_ policy: NativeAgentRuntimePermissionPolicy) -> UInt64? {
        permissionIntent.withLock { intent in
            // A staged launch-only restriction still requires retirement if preferences
            // change again before the provider actor reaches the first update.
            let next = NativeAgentRuntimePermissionPolicy(
                mode: policy.mode,
                allowsSessionToolGrants: policy.allowsSessionToolGrants,
                requiresRestart: policy.requiresRestart || intent.policy.requiresRestart
            )
            guard next != intent.policy else { return nil }
            intent.revision &+= 1
            intent.policy = next
            return intent.revision
        }
    }

    package func applyStagedPermissionPolicy(revision: UInt64) async -> Bool {
        let intent = permissionIntent.withLock { $0 }
        guard !isShuttingDown, intent.revision == revision else { return false }
        sessionAllowedToolNames.removeAll()
        if intent.policy.requiresRestart {
            await failProtocolAndShutdown(message: "Claude stopped to apply the new permission settings. Send another message to continue.")
            return false
        }
        // Only one mode request can be on the wire. An obsolete ACK may describe
        // the process, but never reopens host approvals for a newer intent.
        let previous = permissionTransition
        let transition = Task {
            _ = await previous?.value
            return await self.applyPermissionIntent(intent)
        }
        permissionTransition = transition
        let result = await transition.value
        if permissionTransition == transition { permissionTransition = nil }
        return result
    }

    private func applyPermissionIntent(_ intent: PermissionIntent) async -> Bool {
        guard !isShuttingDown, permissionIntent.withLock({ $0.revision }) == intent.revision else { return false }
        if intent.policy.mode != appliedPermissionMode {
            // An existing process can enter bypass mode only if it was opted in at launch.
            // Leave a narrower live process intact. The next turn can launch with the new setting.
            if Self.isFullAccess(intent.policy.mode), !Self.isFullAccess(config.permissionMode) {
                return false
            }
            guard isInitialized, let request = Self.buildSetPermissionModeRequest(permissionMode: intent.policy.mode) else {
                await failProtocolAndShutdown(message: "Claude stopped to apply the new permission mode. Send another message to continue.")
                return false
            }
            do {
                _ = try await sendControlRequest(request: request, timeoutSeconds: 3, nonblockingWrite: true)
                guard !isShuttingDown else { return false }
                appliedPermissionMode = intent.policy.mode
            } catch {
                await failProtocolAndShutdown(message: "Claude stopped because it could not confirm the new permission mode. Send another message to continue.")
                return false
            }
        }
        guard permissionIntent.withLock({ $0.revision }) == intent.revision else { return false }
        appliedPermissionRevision = intent.revision
        return true
    }

    package func respondToPermissionRequest(id: String, decision: AgentApprovalDecision) async {
        await respondToPermissionRequest(id: id, decision: decision, rememberExplicitSessionApproval: false)
    }

    package func respondToPermissionRequest(
        id: String,
        decision: AgentApprovalDecision,
        rememberExplicitSessionApproval: Bool
    ) async {
        guard !isShuttingDown, let pending = pendingPermissionRequests[id] else { return }
        let intent = permissionIntent.withLock { $0 }
        guard !intent.policy.requiresRestart || decision == .decline || decision == .cancel else { return }
        do {
            try sendPermissionResponse(id: id, decision: decision)
            let toolName = Self.permissionToolName(from: pending.request)
            if rememberExplicitSessionApproval, decision == .acceptForSession,
               intent.revision == pending.permissionRevision, intent.revision == appliedPermissionRevision,
               intent.policy.allowsSessionToolGrants, Self.canAutoApprovePermission(for: toolName)
            {
                sessionAllowedToolNames.insert(toolName)
            }
        } catch {
            await failProtocolAndShutdown(
                message: "Failed to submit Claude approval decision: \(error.localizedDescription)"
            )
        }
    }

    package func autoApproveAdmittedPermissionRequest(
        id: String,
        admission: @Sendable (String) async -> NativeAgentRuntimePermissionAdmission
    ) async -> Bool {
        guard !isShuttingDown, let pending = pendingPermissionRequests[id] else { return true }
        let toolName = Self.permissionToolName(from: pending.request)
        let intent = permissionIntent.withLock { $0 }
        guard isInitialized, intent.revision == appliedPermissionRevision, intent.policy.allowsSessionToolGrants,
              Self.canAutoApprovePermission(for: toolName),
              Self.isFullAccess(appliedPermissionMode) || sessionAllowedToolNames.contains(toolName)
        else { return false }

        let permit = await admission(appliedPermissionMode)
        guard !Task.isCancelled, !isShuttingDown, pendingPermissionRequests[id] != nil else { return true }
        switch permit {
        case .stale: return true
        case .manual: return false
        case .automatic: break
        }
        guard permissionIntent.withLock({ $0.revision }) == intent.revision else { return false }
        do {
            try sendPermissionResponse(id: id, decision: .accept)
            // The request may already have been shown while permissions were changing.
            emit(.approvalCancelled(requestID: id))
        } catch {
            await failProtocolAndShutdown(message: "Failed to submit Claude approval decision: \(error.localizedDescription)")
        }
        return true
    }

    private func sendPermissionResponse(id: String, decision: AgentApprovalDecision) throws {
        guard let pending = pendingPermissionRequests.removeValue(forKey: id) else { return }
        if permissionReceiptByNativeID[pending.requestID] == id {
            permissionReceiptByNativeID.removeValue(forKey: pending.requestID)
        }
        let response = permissionResponsePayload(decision: decision, pendingRequest: pending.request)
        writeRawEventLogRecord(kind: "approval.response.sent", payload: [
            "requestID": pending.requestID,
            "responseReceipt": id,
            "decision": String(describing: decision),
            "response": response
        ] as [String: Any])
        let encoded = try ClaudeSDKProtocolCodec.encodeControlResponseSuccess(requestID: pending.requestID, response: response)
        try sendLine(encoded, shutdownOnFailure: false)
    }

    /// A process-local proof, not a provider-session ID or a configured future launch PID.
    package func activeExpectedAgentPIDRegistration() -> (runID: UUID, pid: pid_t)? {
        guard shutdownTask == nil, !isShuttingDown, hasActiveSession, isInitialized,
              let origin = registeredExpectedAgentPID, origin.cleanup == nil,
              process?.pid == origin.pid else { return nil }
        return (runID, origin.pid)
    }

    package func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        _ = idleRetirement.admitWork()
        isShuttingDown = true
        sessionAllowedToolNames.removeAll()
        configurationLifetime = UUID()
        appliedConfigurationProof = nil
        writeRawEventLogRecord(kind: "session.shutdown")

        failPendingControlRequests(with: ControllerError.processNotRunning)
        // The app listener may not have consumed an approval emitted just before
        // retirement. Deny from the authoritative controller state before closing
        // stdin, without suspending or relying on the listener's pending-ID snapshot.
        // A broken transport must not prevent the remaining shutdown cleanup.
        for id in Array(pendingPermissionRequests.keys) {
            try? sendPermissionResponse(id: id, decision: .cancel)
        }
        cancelAuthoritativeLifecycleState()
        clearTurnIDQueue()

        closeOutputChannelsAndInput()

        let group = process?.processGroupID
        let observer = processExitObserver
        process = nil
        processExitObserver = nil
        let task = Task { await self.finishShutdown(observer: observer, group: group) }
        shutdownTask = task
        await task.value
    }

    private func finishShutdown(observer: ChildProcessExitObserver?, group: pid_t?) async {
        if let observer {
            await ProcessTermination.terminateObservedProcessFamily(
                observer: observer,
                processGroupID: group,
                logger: config.enableDebugLogging ? { print("[ClaudeNativeSession] \($0)") } : { _ in }
            )
        }
        #if DEBUG
            await configurationTestBeforeShutdownCompletion?()
        #endif
        await clearExpectedAgentPIDIfNeeded()
        pendingPermissionRequests.removeAll()
        permissionReceiptByNativeID.removeAll()
        activeLaunchEnvironmentSignature = nil
        isInitialized = false
        hasCompletedInitialFlagSettings = false
        stdoutFramer = LineFramer()

        if let configLease {
            configLease.release()
            self.configLease = nil
        }
        rawEventLogFileURL = nil
        rawEventLogFileSessionID = nil
        hasWrittenRawEventLogHeader = false
        finishEventsStreamIfNeeded()
    }

    private func prepareRuntimeIfNeeded() async throws {
        if configURL != nil {
            return
        }

        let origin = configurationLifetime
        let isRunning = await host.isMCPServerRunning()
        guard !isShuttingDown, configurationLifetime == origin, !Task.isCancelled else { throw CancellationError() }
        guard isRunning else {
            throw AIProviderError.invalidConfiguration(detail: "Could not start MCP server. Check MCP settings and try again.")
        }
        let lease = try await host.prepareMCPLaunchConfig()
        guard !isShuttingDown, configurationLifetime == origin, !Task.isCancelled else {
            lease.release()
            throw CancellationError()
        }
        configLease = lease
    }

    private func startProcessIfNeeded(
        existingSessionID: String?,
        model: String?,
        effortLevel: ClaudeCodeEffortLevel?,
        expectedAgentPIDRegistrar: ExpectedAgentPIDRegistrar?
    ) async throws {
        guard process == nil else { return }
        try ProviderProcessLaunchPolicy.check()

        sessionAllowedToolNames.removeAll()
        pendingPermissionRequests.removeAll()
        permissionReceiptByNativeID.removeAll()
        configurationLifetime = UUID()
        appliedConfigurationProof = nil
        latestFlagSettingsIntentGeneration = 0
        flagSettingsRequestGeneration = 0
        hasCompletedInitialFlagSettings = false

        let origin = configurationLifetime
        let resolvedFlags = try await resolveLaunchFlagSettings(model: model, effortLevel: effortLevel)
        guard !isShuttingDown, configurationLifetime == origin, !Task.isCancelled else { throw CancellationError() }
        let launchEnvironment = resolvedFlags.launchEnvironment
        let environment = await resolvedLaunchEnvironment(
            resolverOverrides: launchEnvironment.environmentOverrides,
            resolverRemovedKeys: launchEnvironment.removedEnvironmentKeys
        )
        let resolvedCommand = CommandPathResolver.resolve(
            config.commandName,
            environment: environment,
            additionalPaths: host.supplementedPathHints(config.additionalPathHints),
            logger: config.enableDebugLogging ? { print("[ClaudeNativeSession] \($0)") } : nil,
            preferredBasenames: [config.commandName]
        )
        storeFlagSettingsRequest(resolvedFlags.request, selection: .init(
            model: model,
            effortLevel: resolvedEffortLevel(model: model, suppliedEffortLevel: effortLevel, fallbackEffortLevel: config.effortLevel)
        ))
        activeLaunchEnvironmentSignature = LaunchEnvironmentSignature(launchEnvironment)
        launchAutoCompactWindowTokens = ClaudeCompatiblePluginAutoCompactWindow.tokens(in: environment)
        var arguments = buildArguments(
            existingSessionID: existingSessionID,
            model: nil
        )
        #if DEBUG
            arguments += host.debugStatusLineArguments(
                launchArguments: ProcessInfo.processInfo.arguments,
                isFirstParty: launchEnvironment.backendID == nil,
                providerArguments: arguments
            )
        #endif

        try Task.checkCancellation()
        guard !isShuttingDown, configurationLifetime == origin else { throw ControllerError.processNotRunning }
        let workingDirectory = resolvedWorkingDirectory()
        let spawned = try ProcessLauncher.spawn(
            command: resolvedCommand,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            purpose: .provider
        )
        writeRawEventLogRecord(
            kind: "process.spawned",
            payload: [
                "command": resolvedCommand,
                "arguments": arguments,
                "workingDirectory": workingDirectory
            ] as [String: Any]
        )
        stdoutFramer = LineFramer()
        stderrTail.removeAll(keepingCapacity: false)
        // Reset authoritative lifecycle state for the new transport instance so we
        // don't inherit the previous process's capability negotiation.
        observedSessionStateChangedEvents = false
        cancelAuthoritativeLifecycleState()
        correlation = ClaudeNativeTurnCorrelation()
        isolatedCompactInput = nil
        compactReceipt = nil
        correlationFailed = false
        hookRejectionWitness = nil
        cooperativeInputIDs.removeAll()
        // Reset runtime init aggregation state so stale metadata doesn't leak across runs.
        initializeResponseSnapshot = nil
        latestRuntimeInitTools = []
        latestRuntimeInitMcpServerStatuses = [:]
        lastEmittedRuntimeInitStatus = nil
        do {
            try host.validateReadSourceFD(spawned.stdout.fileDescriptor, label: "Claude stdout")
            try host.validateReadSourceFD(spawned.stderr.fileDescriptor, label: "Claude stderr")
        } catch {
            try? spawned.stdout.close()
            try? spawned.stderr.close()
            spawned.stdin?.closeFile()
            _ = await ProcessTermination.terminateAndReap(
                pid: spawned.pid,
                processGroupID: spawned.processGroupID,
                logger: config.enableDebugLogging ? { print("[ClaudeNativeSession] \($0)") } : { _ in }
            )
            throw ControllerError.initializationFailed("Failed to start Claude process readers: \(error.localizedDescription)")
        }
        process = spawned
        startReaders(for: spawned)
        await registerExpectedAgentPIDIfNeeded(spawned.pid, registrar: expectedAgentPIDRegistrar)
    }

    private func initializeIfNeeded(systemPromptOverride: String?) async throws {
        guard !isInitialized else { return }

        let request = Self.buildInitializeRequest(systemPromptOverride: systemPromptOverride)

        let initializeResult = try await sendControlRequest(request: request)
        if let returnedSessionID = (initializeResult["session_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !returnedSessionID.isEmpty
        {
            recordObservedSessionID(returnedSessionID)
        }

        let snapshot = Self.parseInitializeResponseSnapshot(from: initializeResult, variant: config.runtimeVariant)
        initializeResponseSnapshot = snapshot

        if config.enableDebugLogging {
            print("[ClaudeNativeSession] initialize response keys: \(initializeResult.keys.sorted())")
            if let account = snapshot.account {
                print("[ClaudeNativeSession] account: \(account.email ?? "none"), org: \(account.organization ?? "none"), sub: \(account.subscriptionType ?? "none")")
            }
        }
        writeRawEventLogRecord(kind: "session.initialized", payload: initializeResult)
        try await applyInitialFlagSettingsIfNeeded()
        try await applyInitialPermissionModeIfNeeded()
        isInitialized = true

        publishRuntimeInitIfChanged()
    }

    private func resolveLaunchFlagSettings(
        model: String?,
        effortLevel suppliedEffortLevel: ClaudeCodeEffortLevel?
    ) async throws -> (launchEnvironment: ClaudeCompatiblePluginLaunchEnvironment, request: [String: Any]?) {
        let hasModelSpecifier = host.hasModelSpecifier(model)
        let requestedModel = hasModelSpecifier
            ? model
            : config.modelString
        let effectiveEffortLevel = resolvedEffortLevel(
            model: model,
            suppliedEffortLevel: suppliedEffortLevel,
            fallbackEffortLevel: config.effortLevel
        )
        let launchEnvironment = try await environmentResolver.resolve(
            variant: config.runtimeVariant,
            requestedModel: requestedModel
        )
        let requestEffortLevel = Self.shouldSuppressEffortSettings(for: launchEnvironment)
            ? nil
            : effectiveEffortLevel
        let request = buildApplyFlagSettingsRequest(
            model: launchEnvironment.effectiveModel,
            effortLevel: requestEffortLevel
        )
        return (launchEnvironment, request)
    }

    /// A turn-scoped effort override must win over the picker's encoded baseline. Otherwise
    /// `claude-opus-5-5:high` silently defeats an Auto effort choice of low or medium.
    private func resolvedEffortLevel(
        model: String?,
        suppliedEffortLevel: ClaudeCodeEffortLevel?,
        fallbackEffortLevel: ClaudeCodeEffortLevel?
    ) -> ClaudeCodeEffortLevel? {
        suppliedEffortLevel
            ?? host.explicitEffortLevel(for: model)
            ?? fallbackEffortLevel
    }

    private func liveFlagSettingsRequiresProcessRestart(for launchEnvironment: ClaudeCompatiblePluginLaunchEnvironment) -> Bool {
        guard let activeLaunchEnvironmentSignature else {
            return false
        }
        return activeLaunchEnvironmentSignature != LaunchEnvironmentSignature(launchEnvironment)
    }

    private func storeFlagSettingsRequest(_ request: [String: Any]?, selection: ConfigurationSelection) {
        requestedConfiguration = selection
        storedFlagSettingsIntentGeneration = latestFlagSettingsIntentGeneration
        appliedConfigurationProof = nil
        flagSettingsRequestGeneration &+= 1
        initialFlagSettingsRequest = request
    }

    private func currentConfigurationProof() -> NativeAgentRuntimeConfigurationProof {
        .init(
            lifetime: configurationLifetime,
            intentGeneration: storedFlagSettingsIntentGeneration,
            requestGeneration: flagSettingsRequestGeneration
        )
    }

    private func applyInitialFlagSettingsIfNeeded() async throws {
        while true {
            let requestGeneration = flagSettingsRequestGeneration
            guard let request = initialFlagSettingsRequest else {
                hasCompletedInitialFlagSettings = true
                appliedConfigurationProof = currentConfigurationProof()
                return
            }
            let flagSettingsResult = try await sendControlRequest(request: request)
            writeRawEventLogRecord(kind: "session.flagSettingsApplied", payload: [
                "settings": request["settings"] ?? NSNull(),
                "response": flagSettingsResult
            ] as [String: Any])
            guard flagSettingsRequestGeneration != requestGeneration else {
                hasCompletedInitialFlagSettings = true
                appliedConfigurationProof = currentConfigurationProof()
                return
            }
        }
    }

    private func applyInitialPermissionModeIfNeeded() async throws {
        let intent = permissionIntent.withLock { $0 }
        guard !intent.policy.requiresRestart,
              !Self.isFullAccess(intent.policy.mode) || Self.isFullAccess(config.permissionMode)
        else { throw ControllerError.configurationNotCurrent }
        if let request = Self.buildSetPermissionModeRequest(permissionMode: intent.policy.mode) {
            let result = try await sendControlRequest(request: request)
            writeRawEventLogRecord(kind: "session.permissionModeInitialized", payload: [
                "requestedMode": request["mode"] ?? NSNull(),
                "response": result
            ] as [String: Any])
        }
        guard !isShuttingDown, permissionIntent.withLock({ $0.revision }) == intent.revision else {
            throw ControllerError.configurationNotCurrent
        }
        appliedPermissionMode = intent.policy.mode
        appliedPermissionRevision = intent.revision
    }

    private static func buildInitializeRequest(systemPromptOverride: String?) -> [String: Any] {
        var request: [String: Any] = ["subtype": "initialize"]
        if let systemPromptOverride {
            request["systemPrompt"] = systemPromptOverride
        }
        return request
    }

    private static func shouldSuppressEffortSettings(for launchEnvironment: ClaudeCompatiblePluginLaunchEnvironment) -> Bool {
        launchEnvironment.suppressesEffortSettings
    }

    private func buildApplyFlagSettingsRequest(model: String?, effortLevel: ClaudeCodeEffortLevel?) -> [String: Any]? {
        var settings: [String: Any] = [:]
        if let model = normalizedFlagSettingsModel(model) {
            settings["model"] = model
        }
        if let effortLevel {
            settings["effortLevel"] = effortLevel.rawValue
        }
        guard !settings.isEmpty else { return nil }
        return [
            "subtype": "apply_flag_settings",
            "settings": settings
        ]
    }

    private func normalizedFlagSettingsModel(_ raw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        guard !host.isDefaultModel(trimmed) else { return nil }
        return trimmed
    }

    private static func buildSetPermissionModeRequest(permissionMode: String) -> [String: Any]? {
        let trimmed = permissionMode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return [
            "subtype": "set_permission_mode",
            "mode": trimmed
        ]
    }

    private func sendControlRequest(
        request: [String: Any],
        timeoutSeconds: TimeInterval? = nil,
        nonblockingWrite: Bool = false
    ) async throws -> [String: Any] {
        #if DEBUG
            if let configurationTestControlRequest {
                return try await configurationTestControlRequest(request)
            }
        #endif
        guard hasActiveSession else {
            throw ControllerError.processNotRunning
        }
        let requestID = makeControlRequestID()
        let payload = try ClaudeSDKProtocolCodec.encodeControlRequest(requestID: requestID, request: request)
        writeRawEventLogRecord(
            kind: "control.request.sent",
            payload: [
                "requestID": requestID,
                "request": request,
                "expectsResponse": true
            ] as [String: Any]
        )
        // Register the continuation and optional timeout BEFORE writing to stdin.
        // This avoids a race where Claude replies before the continuation is stored,
        // which would silently lose the ACK.
        return try await withCheckedThrowingContinuation { continuation in
            pendingControlRequests[requestID] = continuation
            if let timeoutSeconds, timeoutSeconds > 0 {
                let timeoutNanos = UInt64(timeoutSeconds * 1_000_000_000)
                pendingControlRequestTimeoutTasks[requestID] = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanos)
                        await self?.handleControlRequestTimeout(requestID: requestID)
                    } catch {
                        return
                    }
                }
            }
            do {
                try sendLine(payload, shutdownOnFailure: !nonblockingWrite, nonblockingWrite: nonblockingWrite)
            } catch {
                // Writing failed — clean up the continuation and timeout, then resume with error.
                pendingControlRequests.removeValue(forKey: requestID)
                pendingControlRequestTimeoutTasks[requestID]?.cancel()
                pendingControlRequestTimeoutTasks.removeValue(forKey: requestID)
                continuation.resume(throwing: error)
            }
        }
    }

    private func sendControlRequestWithoutResponse(request: [String: Any]) throws {
        guard process != nil else {
            throw ControllerError.processNotRunning
        }
        let requestID = makeControlRequestID()
        let payload = try ClaudeSDKProtocolCodec.encodeControlRequest(requestID: requestID, request: request)
        writeRawEventLogRecord(
            kind: "control.request.sent",
            payload: [
                "requestID": requestID,
                "request": request,
                "expectsResponse": false
            ] as [String: Any]
        )
        try sendLine(payload)
    }

    private func sendLine(_ lineData: Data, shutdownOnFailure: Bool = true, nonblockingWrite: Bool = false) throws {
        #if DEBUG
            if let configurationTestWrite {
                guard !configurationTestInputClosed else { throw ControllerError.processNotRunning }
                try configurationTestWrite(lineData)
                return
            }
        #endif
        guard let process else {
            throw ControllerError.processNotRunning
        }
        writeRawEventLogRecord(kind: "protocol.outbound.raw", payload: lineRecordPayload(from: lineData))
        do {
            // Combine JSON body and newline into a single write to ensure atomic
            // delivery to the CLI's stdin pipe. Two separate writes could theoretically
            // be split if the pipe reader consumes data between them.
            var frame = lineData
            frame.append(0x0A)
            if isShuttingDown, let input = process.stdin {
                try Self.writeRetirementFrame(frame, to: input.fileDescriptor)
            } else if nonblockingWrite, let input = process.stdin {
                let fd = input.fileDescriptor
                let flags = fcntl(fd, F_GETFL)
                guard flags >= 0 else { throw FDWriteError.system(errno: errno) }
                defer { _ = fcntl(fd, F_SETFL, flags) }
                try Self.writeRetirementFrame(frame, to: fd)
            } else {
                try process.stdin?.write(contentsOf: frame)
            }
        } catch {
            // Stdin is broken — the process is dead or dying. Schedule teardown so the
            // child process doesn't linger (mirrors Codex's terminateTransport behavior).
            // shutdown() is idempotent (guards on isShuttingDown).  Control-response
            // callers can disable this so they can emit failed turn completion before
            // shutdown clears the active MCP-controlled turn context.
            if shutdownOnFailure {
                Task { await self.shutdown() }
            }
            throw ControllerError.inputWriteFailed(error.localizedDescription)
        }
    }

    /// Retirement is best effort: a child that stopped reading must not hold up
    /// termination/reaping. The descriptor is closed immediately after these writes.
    package nonisolated static func writeRetirementFrame(_ frame: Data, to fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0,
              fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1,
              fcntl(fd, F_SETNOSIGPIPE, 1) != -1
        else { throw FDWriteError.system(errno: errno) }
        try FDWriteSupport.writeAll(frame, to: fd)
    }

    private func startReaders(for process: SpawnedProcess) {
        let lifetime = configurationLifetime
        let stdout = FileHandleChunkChannel(adopting: process.stdout, label: "RepoPrompt.Claude.stdout")
        let stderr = FileHandleChunkChannel(adopting: process.stderr, label: "RepoPrompt.Claude.stderr")
        stdoutChunkChannel = stdout
        stderrChunkChannel = stderr
        // A descendant can inherit both pipes and prevent EOF after the direct
        // child exits. Bound the drain on this launch's channels only. The single
        // stdout consumer still processes buffered frames and owns EOF handling.
        processExitObserver = ChildProcessExitObserver.observe(pid: process.pid) { _ in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(500)) { [weak stdout, weak stderr] in
                stdout?.close()
                stderr?.close()
            }
        }
        stdoutConsumerTask = Task { [weak self] in
            for await chunk in stdout.stream {
                guard let self, !Task.isCancelled else { return }
                await handleStdoutChunk(chunk, lifetime: lifetime)
            }
            guard !Task.isCancelled else { return }
            await self?.handleStdoutEOF(lifetime: lifetime)
        }
        stderrConsumerTask = Task { [weak self] in
            for await chunk in stderr.stream {
                guard let self, !Task.isCancelled else { return }
                await handleStderrChunk(chunk, lifetime: lifetime)
            }
        }
    }

    private func handleStderrChunk(_ data: Data, lifetime: UUID) {
        guard lifetime == configurationLifetime else { return }
        appendTail(&stderrTail, chunk: data, limit: 256 * 1024)
        writeRawEventLogRecord(kind: "process.stderr", payload: lineRecordPayload(from: data))
        if config.enableDebugLogging,
           let text = String(data: data, encoding: .utf8),
           !text.isEmpty
        {
            print("[ClaudeNativeSession][stderr] \(text)")
        }
    }

    private enum StdoutChunkEvent {
        case line(Data)
        case diagnostic(LineFramer.Diagnostic)
    }

    private func handleStdoutChunk(_ data: Data, lifetime: UUID) async {
        guard lifetime == configurationLifetime else { return }
        var events: [StdoutChunkEvent] = []
        stdoutFramer.feed(data, onDiagnostic: { diagnostic in
            events.append(.diagnostic(diagnostic))
        }) { line in
            events.append(.line(line))
        }
        for event in events {
            guard lifetime == configurationLifetime else { return }
            switch event {
            case let .line(line):
                await handleLine(line)
            case let .diagnostic(diagnostic):
                switch diagnostic {
                case let .overflow(droppedBytes, retainedBytes):
                    hookRejectionWitness = nil
                    emitSemanticUncertainty("Provider stream overflow")
                    writeRawEventLogRecord(kind: "framer.overflow", payload: [
                        "droppedBytes": droppedBytes,
                        "retainedBytes": retainedBytes
                    ] as [String: Any])
                    if config.enableDebugLogging {
                        print("[ClaudeNativeSession] LineFramer overflow: dropped \(droppedBytes) bytes, retained \(retainedBytes) bytes")
                    }
                case .nonJSONCandidateQuoteStateReset:
                    writeRawEventLogRecord(kind: "framer.nonJSONCandidateReset")
                }
            }
        }
    }

    private func handleLine(_ lineData: Data) async {
        writeRawEventLogRecord(kind: "protocol.inbound.raw", payload: lineRecordPayload(from: lineData))
        do {
            guard let inbound = try ClaudeSDKProtocolCodec.decodeLine(lineData) else { return }
            routeInboundMessage(inbound)
        } catch let codecError as ClaudeSDKProtocolCodec.CodecError {
            hookRejectionWitness = nil
            emitSemanticUncertainty("Provider stream recovery")
            if case .invalidJSON = codecError {
                if recoverConcatenatedInboundMessagesIfNeeded(from: lineData)
                    || recoverEmbeddedInboundTailIfNeeded(from: lineData)
                    || recoverInvalidJSONStringControlCharsIfNeeded(from: lineData)
                    || recoverPlaintextAssistantDeltaIfNeeded(from: lineData)
                {
                    return
                }
            }
            let preview = String(data: lineData.prefix(512), encoding: .utf8) ?? "<non-utf8>"
            writeRawEventLogRecord(kind: "protocol.decode.skipped", payload: [
                "preview": preview,
                "codecError": String(describing: codecError)
            ])
            emitDebugDecodeSkippedNotice(codecError: codecError, preview: preview)
            if config.enableDebugLogging {
                print("[ClaudeNativeSession] skipping undecodable protocol line: \(preview) | codecError=\(codecError)")
            }
            // Be tolerant of malformed/non-JSON protocol lines so one bad payload
            // doesn't kill an otherwise healthy Claude run.
            return
        } catch {
            hookRejectionWitness = nil
            let preview = String(data: lineData.prefix(512), encoding: .utf8) ?? "<non-utf8>"
            writeRawEventLogRecord(kind: "protocol.decode.failed", payload: [
                "preview": preview,
                "error": error.localizedDescription
            ])
            if config.enableDebugLogging {
                print("[ClaudeNativeSession] failed decoding line: \(preview) | error=\(error)")
            }
            await failProtocolAndShutdown(message: "Claude protocol decode failure: \(preview)")
        }
    }

    private func routeInboundMessage(_ inbound: ClaudeSDKProtocolCodec.InboundMessage) {
        switch inbound {
        case let .streamPayload(payload):
            writeRawEventLogRecord(kind: "protocol.inbound.streamPayload", payload: payload)
            if handleOrderedIngressHookRejectionIfNeeded(payload) {
                return
            }
            handleStreamPayload(payload)
        case let .controlRequest(request):
            hookRejectionWitness = nil
            writeRawEventLogRecord(kind: "protocol.inbound.controlRequest", payload: [
                "requestID": request.requestID,
                "subtype": request.subtype,
                "request": request.request
            ] as [String: Any])
            handleControlRequest(request)
        case let .controlResponse(response):
            hookRejectionWitness = nil
            writeRawEventLogRecord(kind: "protocol.inbound.controlResponse", payload: [
                "requestID": response.requestID,
                "subtype": response.subtype,
                "response": response.response ?? NSNull(),
                "error": response.error ?? NSNull(),
                "pendingPermissionRequestsCount": response.pendingPermissionRequests.count
            ] as [String: Any])
            handleControlResponse(response)
        case let .controlCancelRequest(requestID):
            hookRejectionWitness = nil
            writeRawEventLogRecord(kind: "protocol.inbound.controlCancelRequest", payload: ["requestID": requestID])
            handleControlCancelRequest(requestID: requestID)
        case .keepAlive:
            hookRejectionWitness = nil
            writeRawEventLogRecord(kind: "protocol.inbound.keepAlive")
        }
    }

    private func handleOrderedIngressHookRejectionIfNeeded(_ payload: [String: Any]) -> Bool {
        guard !isShuttingDown else {
            hookRejectionWitness = nil
            return false
        }
        if let warning = Self.parseBlockedByHookInformational(from: payload) {
            let witness = hookRejectionWitness
            hookRejectionWitness = nil
            guard !correlationFailed else { return true }
            recordObservedSessionID(Self.firstSessionIdentifier(in: payload))
            if case let .completed(rejectedID) = witness,
               correlation.enabled,
               cooperativeInputIDs.contains(rejectedID),
               correlation.containsOutstanding(rejectedID)
            {
                do {
                    try correlation.rejectOutstanding(rejectedID)
                    cooperativeInputIDs.remove(rejectedID)
                    writeRawEventLogRecord(kind: "cooperative.hookRejected", payload: [
                        "commandUUID": rejectedID.uuidString,
                        "warning": warning
                    ] as [String: Any])
                    emit(.stream(AIStreamResult(type: "system", text: warning)))
                    emit(.turnsCompleted(turnIDs: [rejectedID], status: .failed))
                    return true
                } catch {
                    correlationFailed = true
                    failProtocolAndShutdownSoon(message: "Claude input correlation failed; the process must be restarted.")
                    return true
                }
            }
            if correlation.enabled,
               cooperativeInputIDs.contains(where: { correlation.containsOutstanding($0) })
            {
                correlationFailed = true
                failProtocolAndShutdownSoon(message: "Claude input correlation failed; the process must be restarted.")
                return true
            }
            return false
        }
        if !Self.isSubagentActivity(payload),
           payload["type"] as? String == "command_lifecycle"
        {
            let state = payload["state"] as? String
            let commandID = (payload["command_uuid"] as? String).flatMap(UUID.init(uuidString:))
            if state == "started", let commandID,
               cooperativeInputIDs.contains(commandID),
               correlation.containsOutstanding(commandID)
            {
                hookRejectionWitness = .started(commandID)
            } else if state == "completed", let commandID,
                      hookRejectionWitness == .started(commandID),
                      cooperativeInputIDs.contains(commandID),
                      correlation.containsOutstanding(commandID)
            {
                hookRejectionWitness = .completed(commandID)
            } else {
                hookRejectionWitness = nil
            }
            return false
        }
        hookRejectionWitness = nil
        return false
    }

    private static func parseBlockedByHookInformational(from payload: [String: Any]) -> String? {
        guard !isSubagentActivity(payload),
              payload["type"] as? String == "system",
              (payload["subtype"] as? String)?.lowercased() == "informational",
              strictBool(payload["prevent_continuation"]) == true,
              let outcome = payload["prompt_submit_outcome"] as? [String: Any],
              outcome["kind"] as? String == "blocked_by_hook",
              strictBool(outcome["prompt_kept"]) == false
        else {
            return nil
        }
        if let content = (payload["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !content.isEmpty
        {
            return content
        }
        if let reason = (outcome["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !reason.isEmpty
        {
            return reason
        }
        return "Prompt was blocked by a hook."
    }

    private static func strictBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return nil
        }
        return number.boolValue
    }

    /// Maximum line size (in bytes) for which we attempt concatenated-segment recovery.
    /// Beyond this threshold the String conversion + brace-depth scan is too expensive.
    private static let maxConcatenatedRecoveryBytes = 2 * 1024 * 1024 // 2 MB

    private func recoverConcatenatedInboundMessagesIfNeeded(from lineData: Data) -> Bool {
        // Skip expensive String conversion + brace-depth scan for very large payloads.
        guard lineData.count <= Self.maxConcatenatedRecoveryBytes else {
            writeRawEventLogRecord(kind: "protocol.decode.concatenatedRecoverySkipped", payload: [
                "byteCount": lineData.count,
                "threshold": Self.maxConcatenatedRecoveryBytes
            ])
            return false
        }
        let tokens = Self.splitConcatenatedJSONObjectPayloads(lineData)
        let payloadCount = tokens.count {
            if case .payload = $0 { return true }
            return false
        }
        guard payloadCount > 1 else { return false }

        var recoveredCount = 0
        for token in tokens {
            switch token {
            case .gap:
                hookRejectionWitness = nil
            case let .payload(segment):
                do {
                    guard let inbound = try ClaudeSDKProtocolCodec.decodeLine(segment) else { continue }
                    recoveredCount += 1
                    writeRawEventLogRecord(kind: "protocol.inbound.recoveredSegment", payload: lineRecordPayload(from: segment))
                    routeInboundMessage(inbound)
                } catch {
                    hookRejectionWitness = nil
                    let preview = String(data: segment.prefix(256), encoding: .utf8) ?? "<non-utf8>"
                    writeRawEventLogRecord(kind: "protocol.decode.recoveredSegmentSkipped", payload: [
                        "preview": preview,
                        "error": error.localizedDescription
                    ])
                }
            }
        }

        if recoveredCount > 0 {
            writeRawEventLogRecord(kind: "protocol.decode.recovered", payload: [
                "segments": payloadCount,
                "recoveredSegments": recoveredCount
            ])
            return true
        }
        return false
    }

    /// Maximum number of trailing bytes to scan when attempting tail recovery.
    /// Prevents huge String allocations for multi-megabyte corrupted lines.
    private static let maxTailRecoveryScanBytes = 256 * 1024 // 256 KB

    private func recoverEmbeddedInboundTailIfNeeded(from lineData: Data) -> Bool {
        guard !lineData.isEmpty else { return false }

        // Only scan the last N bytes to limit worst-case cost.
        let scanWindow: Data
        let scanOffset: Int
        if lineData.count > Self.maxTailRecoveryScanBytes {
            scanOffset = lineData.count - Self.maxTailRecoveryScanBytes
            scanWindow = lineData.suffix(Self.maxTailRecoveryScanBytes)
        } else {
            scanOffset = 0
            scanWindow = lineData
        }

        // Search for the marker bytes in Data directly (avoid converting the entire payload to String).
        let markerOffsets = Self.jsonObjectStartOffsetsInData(scanWindow)
        guard !markerOffsets.isEmpty else { return false }

        // Skip the first offset if it points to the very start of the original lineData
        // (that's the same parse that already failed upstream).
        let candidateOffsets: [Int] = if markerOffsets.first == 0, scanOffset == 0 {
            Array(markerOffsets.dropFirst())
        } else {
            markerOffsets
        }
        guard !candidateOffsets.isEmpty else { return false }

        // Try candidates from the end (prefer the rightmost / latest embedded JSON).
        for offset in candidateOffsets.reversed() {
            let absoluteOffset = scanOffset + offset
            let suffixData = lineData.suffix(from: lineData.startIndex + absoluteOffset)
            do {
                guard let inbound = try ClaudeSDKProtocolCodec.decodeLine(suffixData) else { continue }
                let preview = makeUTF8Sample(from: suffixData, limit: 180)?.0 ?? "<non-utf8>"
                writeRawEventLogRecord(kind: "protocol.inbound.recoveredTail", payload: [
                    "startOffset": absoluteOffset,
                    "byteCount": suffixData.count,
                    "preview": preview
                ])
                routeInboundMessage(inbound)
                return true
            } catch {
                continue
            }
        }
        return false
    }

    /// Finds byte offsets of the NDJSON marker `{"type":"` in raw Data, without String conversion.
    private static let jsonObjectMarkerBytes: [UInt8] = Array("{\"type\":\"".utf8)

    private static func jsonObjectStartOffsetsInData(_ data: Data) -> [Int] {
        guard data.count >= jsonObjectMarkerBytes.count else { return [] }
        var offsets: [Int] = []
        let markerLength = jsonObjectMarkerBytes.count
        let searchLimit = data.count - markerLength
        data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0 ... searchLimit {
                var matches = true
                for j in 0 ..< markerLength {
                    if baseAddress[i + j] != jsonObjectMarkerBytes[j] {
                        matches = false
                        break
                    }
                }
                if matches {
                    offsets.append(i)
                }
            }
        }
        return offsets
    }

    private func recoverInvalidJSONStringControlCharsIfNeeded(from lineData: Data) -> Bool {
        guard let repaired = repairJSONStringControlCharacters(lineData) else { return false }
        do {
            guard let inbound = try ClaudeSDKProtocolCodec.decodeLine(repaired) else { return false }
            writeRawEventLogRecord(kind: "protocol.decode.recoveredJSONStringControlChars", payload: lineRecordPayload(from: repaired))
            routeInboundMessage(inbound)
            return true
        } catch {
            return false
        }
    }

    private func recoverPlaintextAssistantDeltaIfNeeded(from lineData: Data) -> Bool {
        guard turnInFlight else { return false }
        guard let text = Self.recoverablePlaintextAssistantFragment(from: lineData) else {
            return false
        }
        writeRawEventLogRecord(kind: "protocol.decode.recoveredPlaintext", payload: [
            "preview": String(text.prefix(200)),
            "length": text.count
        ] as [String: Any])
        // Recovery is still subject to execution ownership; a queued host input is not its owner.
        if !correlationFailed, !correlation.enabled || correlation.ownsOutput || correlation.ownsProviderOutput {
            emit(.stream(AIStreamResult(type: "content", text: text)))
        }
        return true
    }

    private func emitDebugDecodeSkippedNotice(
        codecError: ClaudeSDKProtocolCodec.CodecError,
        preview: String
    ) {
        #if DEBUG
            decodeSkippedWarningCount += 1
            let compactPreview = preview
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = compactPreview.isEmpty ? "<empty>" : String(compactPreview.prefix(140))
            let warning = "⚠️ DEBUG: Claude skipped undecodable stream line #\(decodeSkippedWarningCount) (\(codecError)): \(snippet)"
            emit(.stream(AIStreamResult(type: "system", text: warning)))
        #endif
    }

    package static func recoverablePlaintextAssistantFragment(from lineData: Data) -> String? {
        guard let rawText = String(data: lineData, encoding: .utf8) else {
            return nil
        }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              text.count >= 40,
              !text.contains("\t"),
              !text.hasPrefix("{"),
              !text.hasPrefix("["),
              !text.contains("{\"type\":\"")
        else {
            return nil
        }

        let letters = text.unicodeScalars.reduce(into: 0) { partialResult, scalar in
            if CharacterSet.letters.contains(scalar) {
                partialResult += 1
            }
        }
        guard letters >= 24 else { return nil }

        let longWordCount = text
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .count(where: { $0.count >= 4 })

        guard longWordCount >= 4 else { return nil }

        let braceSymbolCount = text.unicodeScalars.reduce(into: 0) { partialResult, scalar in
            if "{}[];".unicodeScalars.contains(scalar) {
                partialResult += 1
            }
        }
        guard braceSymbolCount <= 8 else { return nil }

        if text.hasPrefix(".") || text.hasPrefix("/") {
            return nil
        }
        return text
    }

    private enum ConcatenatedRecoveryToken {
        case payload(Data)
        case gap
    }

    private static func splitConcatenatedJSONObjectPayloads(_ data: Data) -> [ConcatenatedRecoveryToken] {
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return [] }
        var results: [ConcatenatedRecoveryToken] = []
        var start: String.Index?
        var depth = 0
        var inString = false
        var escaping = false
        var sawGap = false

        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if start == nil {
                if character == "{" {
                    if sawGap {
                        results.append(.gap)
                        sawGap = false
                    }
                    start = index
                    depth = 1
                    inString = false
                    escaping = false
                } else if !character.isWhitespace {
                    sawGap = true
                }
                index = text.index(after: index)
                continue
            }

            if inString {
                if escaping {
                    escaping = false
                } else if character == "\\" {
                    escaping = true
                } else if character == "\"" {
                    inString = false
                }
            } else {
                if character == "\"" {
                    inString = true
                } else if character == "{" {
                    depth += 1
                } else if character == "}" {
                    depth -= 1
                    if depth == 0, let segmentStart = start {
                        let segmentEnd = text.index(after: index)
                        let segment = String(text[segmentStart ..< segmentEnd])
                        if let segmentData = segment.data(using: .utf8), !segmentData.isEmpty {
                            results.append(.payload(segmentData))
                        }
                        start = nil
                    }
                }
            }
            index = text.index(after: index)
        }
        if start != nil || sawGap {
            results.append(.gap)
        }
        return results
    }

    private func handleStreamPayload(_ payload: [String: Any]) {
        guard !isShuttingDown, idleRetirement.admitWork() else { return }
        let isResultPayload = payload["type"] as? String == "result"
        // A subordinate result must never consume a main-thread input or install a hold.
        if isResultPayload, Self.isSubagentActivity(payload) { return }
        let isCompactBoundary = payload["type"] as? String == "system" && payload["subtype"] as? String == "compact_boundary"
        let compactInputID = isCompactBoundary ? compactBoundaryInputID(payload) : nil
        if isCompactBoundary, let isolatedCompactInput, correlation.onlyOutstandingInputID == isolatedCompactInput.id {
            // Foreign or stale boundary frames must not change the active conversation or become
            // an occupancy fence for this exact maintenance turn.
            guard compactInputID != nil else { return }
        } else {
            recordObservedSessionID(Self.firstSessionIdentifier(in: payload))
        }
        #if DEBUG
            if host.isReasoningExtractionEnabled() {
                let debugPayloadType = (payload["type"] as? String) ?? "<missing>"
                if debugPayloadType == "stream_event" || debugPayloadType == "assistant" || debugPayloadType == "message" || debugPayloadType == "result" {
                    let event = payload["event"] as? [String: Any]
                    let eventType = event?["type"] as? String
                    let delta = event?["delta"] as? [String: Any]
                    let deltaType = delta?["type"] as? String
                    reasoningDebug("payload type=\(debugPayloadType) eventType=\(eventType ?? "nil") deltaType=\(deltaType ?? "nil") keys=\(payload.keys.sorted())")
                }
            }
        #endif
        if let (tools, mcpStatuses) = Self.parseSystemInitFields(from: payload) {
            let wasEnabled = correlation.enabled
            correlation.observeInit(payload)
            if !wasEnabled, correlation.enabled { turnWasInterrupted = false }
            latestRuntimeInitTools = tools
            latestRuntimeInitMcpServerStatuses = mcpStatuses
            writeRawEventLogRecord(kind: "runtime.init.stream", payload: [
                "sessionID": sessionID ?? "",
                "tools": tools,
                "mcpServerStatuses": mcpStatuses
            ] as [String: Any])
            publishRuntimeInitIfChanged()
        }

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return
        }
        // Preserve quota telemetry separately from transcript events, including routine
        // "allowed" events that the transcript translator intentionally suppresses.
        if payload["type"] as? String == "rate_limit_event",
           let rateLimit = ClaudeCompatiblePluginRateLimitInfo.decodeEvent(data)
        {
            emit(.rateLimit(ClaudeCompatibleProviderRuntimeBridge.quotaObservation(from: rateLimit)))
        }
        // Translation always runs, even when output has no host owner: it maintains
        // provider session/model and tool-invocation context.
        let streamResults = translator.parseNDJSONLine(data)
        guard !correlationFailed else { return }
        var completion: DeferredCompletion?
        var ownsOutput = true
        if correlation.enabled {
            do {
                let previousProviderTurnID = correlation.providerTurnID
                var frameOwnsOutput: Bool?
                if Self.isMainThreadActivity(payload) {
                    // The synthetic rejection isn't a provider-initiated turn. If marked with
                    // a host identity, ordinary correlation can still use that exact evidence.
                    if ClaudeCompatibleProviderRuntimeBridge.isSyntheticSizeRejection(payload),
                       try ClaudeNativeTurnCorrelation.inputIDs(payload) == nil
                    {
                        frameOwnsOutput = false
                    } else {
                        frameOwnsOutput = try correlation.observeActivity(payload)
                    }
                } else if !Self.isSubagentActivity(payload),
                          payload["type"] as? String == "command_lifecycle",
                          payload["state"] as? String == "started",
                          let commandID = (payload["command_uuid"] as? String).flatMap(UUID.init(uuidString:))
                {
                    frameOwnsOutput = correlation.observeCommandLifecycleStarted(commandID)
                }
                if let providerID = correlation.providerTurnID, providerID != previousProviderTurnID {
                    emit(.providerTurnStarted(turnID: providerID))
                }
                if isResultPayload {
                    if correlation.hasOutstanding,
                       ClaudeCompatibleProviderRuntimeBridge.classifySizeFailure(payload, conversationID: sessionID)?.source == .localCLIRejection,
                       try ClaudeNativeTurnCorrelation.inputIDs(payload) == nil
                    {
                        // The capture is unkeyed. After keyed negotiation, no FIFO guess can
                        // safely answer host input or attach a poisoned-conversation hold.
                        throw ClaudeNativeTurnCorrelation.CorrelationError.missingAnswerIdentity
                    }
                    var answeringPayload = payload
                    if correlation.providerTurnID == nil, try ClaudeNativeTurnCorrelation.inputIDs(payload) == nil,
                       let compactAnswer = compactReceipt?.unkeyedCommandAnswer(payload, currentConversation: sessionID)
                    {
                        answeringPayload["user_message_uuid"] = compactAnswer.uuidString
                    }
                    let resolved = try correlation.resolve(answeringPayload)
                    cooperativeInputIDs.subtract(resolved.inputIDs)
                    ownsOutput = !resolved.inputIDs.isEmpty || resolved.providerTurnID != nil
                    let stopReason = streamResults.last(where: { $0.type == "message_stop" })?.stopReason
                    let status: TurnStatus = resolved.interrupted ? .cancelled : determineTurnStatus(from: payload, stopReasonHint: stopReason)
                    completion = DeferredCompletion(executionID: resolved.executionID, inputIDs: resolved.inputIDs + (resolved.providerTurnID.map { [$0] } ?? []), status: status, keyed: true)
                } else {
                    // Reject subagent frames without changing main-thread ownership.
                    ownsOutput = !Self.isSubagentActivity(payload) && (frameOwnsOutput ?? (correlation.ownsOutput || correlation.ownsProviderOutput))
                }
            } catch {
                correlationFailed = true
                failProtocolAndShutdownSoon(message: "Claude input correlation failed; the process must be restarted.")
                ownsOutput = false
            }
        }
        if !streamResults.contains(where: { $0.type == "event" }), Self.hasUnattributedAssistantMessage(payload) {
            emitSemanticUncertainty("Unclassified provider activity")
        }
        #if DEBUG
            if host.isReasoningExtractionEnabled() {
                let debugPayloadType = (payload["type"] as? String) ?? "<missing>"
                if streamResults.isEmpty {
                    let event = payload["event"] as? [String: Any]
                    let eventType = event?["type"] as? String
                    let delta = event?["delta"] as? [String: Any]
                    let deltaType = delta?["type"] as? String
                    if debugPayloadType == "stream_event" || deltaType?.contains("thinking") == true {
                        reasoningDebug("translator produced no results for payload type=\(debugPayloadType) eventType=\(eventType ?? "nil") deltaType=\(deltaType ?? "nil") deltaKeys=\(delta?.keys.sorted() ?? [])")
                    }
                } else if streamResults.contains(where: { $0.type == "reasoning" }) {
                    let summaries = streamResults.map { result in
                        "\(result.type):text=\(result.text?.count ?? 0):reasoning=\(result.reasoning?.count ?? 0)"
                    }.joined(separator: ",")
                    reasoningDebug("translator results include reasoning count=\(streamResults.count) summaries=\(summaries)")
                }
            }
        #endif
        if let translatorSessionID = translator.cliSessionID,
           !translatorSessionID.isEmpty
        {
            recordObservedSessionID(translatorSessionID)
        }

        if !correlationFailed, !Self.isSubagentActivity(payload) {
            if isResultPayload {
                let answered = correlation.enabled ? completion?.inputIDs : nil
                if let evidence = compactReceipt?.finish(
                    payload, answeredIDs: answered, isKeyed: correlation.enabled,
                    currentConversation: sessionID
                ) {
                    emit(.stream(AIStreamResult(type: AIStreamResult.transportActivityType, text: nil, claudeCompactEvidence: evidence)))
                }
                compactReceipt = nil
            } else if correlation.providerTurnID == nil {
                compactReceipt?.observeBoundary(payload)
            } else {
                compactReceipt = nil
            }
        }

        // Only complete a turn when the original payload is a "result" type — the
        // authoritative turn-boundary signal from the SDK.  Forwarded stream events
        // (message_delta with stop_reason, message_stop) can also produce translated
        // "message_stop" results, but they are NOT turn boundaries; using them would
        // cause pendingTurnIDs to desynchronize when multiple message_stop results
        // arrive per turn.
        for var result in streamResults {
            if result.type == "system" {
                result.nativeCompactInputID = compactInputID
            }
            #if DEBUG
                if host.isReasoningExtractionEnabled(), result.type == "reasoning" {
                    let text = result.reasoning ?? result.text ?? ""
                    reasoningDebug("emitting reasoning stream result len=\(text.count) snippet=\(reasoningDebugSnippet(text))")
                }
            #endif
            if let providerSessionID = result.providerSessionID,
               !providerSessionID.isEmpty
            {
                recordObservedSessionID(providerSessionID)
            }
            let logPayload = streamResultLogPayload(result)

            // Track session_state_changed events for authoritative lifecycle gating.
            if result.type == "session_state_changed" {
                observedSessionStateChangedEvents = true
                writeRawEventLogRecord(kind: "translator.streamResult", payload: logPayload)
                emit(.stream(result))
                if result.text?.lowercased() == "idle" {
                    completeNextDeferredTurnIfPending()
                }
                continue
            }

            // task_progress events flow through as run-state updates, not transcript rows
            if result.type == "task_progress" {
                writeRawEventLogRecord(kind: "translator.streamResult", payload: logPayload)
                emit(.stream(result))
                continue
            }

            if correlation.enabled, !ownsOutput, Self.requiresHostOutputOwner(result) {
                writeRawEventLogRecord(kind: "translator.unownedStreamResult", payload: logPayload)
                continue
            }
            if shouldSuppressUserFacingStreamResult(result) {
                emitSemanticUncertainty("Suppressed provider activity")
                writeRawEventLogRecord(kind: "translator.streamResultSuppressed", payload: logPayload)
                continue
            }
            writeRawEventLogRecord(kind: "translator.streamResult", payload: logPayload)
            emit(.stream(result))
            if isResultPayload, result.type == "message_stop", !correlation.enabled {
                guard hasPendingTurnIDs else {
                    assertionFailure("[ClaudeController] result message_stop with no pending turn IDs — possible protocol drift")
                    continue
                }
                let status = determineTurnStatus(from: payload, stopReasonHint: result.stopReason)
                if observedSessionStateChangedEvents {
                    // The resolved record keeps host work in flight until idle/fallback,
                    // without letting another send change this result's target.
                    let id = dequeueTurnID()
                    deferredCompletions.append(DeferredCompletion(executionID: id, inputIDs: [id], status: status))
                    scheduleAuthoritativeIdleFallbackIfNeeded()
                } else {
                    // Legacy mode: complete immediately on result/message_stop.
                    let completedTurnID = dequeueTurnID()
                    emit(.turnCompleted(turnID: completedTurnID, status: status))
                }
            }
        }
        if let completion, !completion.inputIDs.isEmpty {
            if observedSessionStateChangedEvents {
                deferredCompletions.append(completion)
                scheduleAuthoritativeIdleFallbackIfNeeded()
            } else {
                emitCompletion(completion)
            }
        }
    }

    private func compactBoundaryInputID(_ payload: [String: Any]) -> UUID? {
        guard !Self.isSubagentActivity(payload), let input = isolatedCompactInput,
              correlation.onlyOutstandingInputID == input.id, correlation.providerTurnID == nil,
              sessionID == input.conversation,
              Self.firstSessionIdentifier(in: payload).map({ $0 == input.conversation }) != false
        else { return nil }
        do {
            if let ids = try ClaudeNativeTurnCorrelation.inputIDs(payload), ids != [input.id] { return nil }
            return input.id
        } catch {
            return nil
        }
    }

    private static func isSubagentActivity(_ payload: [String: Any]) -> Bool {
        ["parent_tool_use_id", "parentToolUseId"].contains { key in
            guard let parent = payload[key] as? String else { return false }
            return !parent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private static func isMainThreadActivity(_ payload: [String: Any]) -> Bool {
        guard !isSubagentActivity(payload) else { return false }
        switch payload["type"] as? String {
        case "assistant", "message": return true
        case "stream_event": return (payload["event"] as? [String: Any])?["type"] as? String == "message_start"
        default: return false
        }
    }

    private static func requiresHostOutputOwner(_ result: AIStreamResult) -> Bool {
        switch result.type {
        case "content", "final_content", "reasoning", "usage", "message_stop", "tool_call", "tool_result",
             "harness_empty_output_reprompt_candidate": true
        default: false
        }
    }

    private func emitCompletion(_ completion: DeferredCompletion) {
        if !completion.keyed, let id = completion.inputIDs.first {
            emit(.turnCompleted(turnID: id, status: completion.status))
        } else if !completion.inputIDs.isEmpty {
            emit(.turnsCompleted(turnIDs: completion.inputIDs, status: completion.status))
        }
    }

    private func completeNextDeferredTurnIfPending() {
        guard !deferredCompletions.isEmpty else { return }
        let completion = deferredCompletions.removeFirst()
        authoritativeIdleFallbackTask?.cancel()
        authoritativeIdleFallbackTask = nil
        emitCompletion(completion)
        scheduleAuthoritativeIdleFallbackIfNeeded()
    }

    /// Schedules a fallback timer for the head of the deferred completion queue.
    /// If `idle` does not arrive within `authoritativeTurnIdleFallbackSeconds`,
    /// the turn completes anyway. Each task carries a generation token so stale
    /// tasks that wake after cancellation are safely ignored.
    private func scheduleAuthoritativeIdleFallbackIfNeeded() {
        guard !deferredCompletions.isEmpty else {
            authoritativeIdleFallbackTask?.cancel()
            authoritativeIdleFallbackTask = nil
            return
        }
        // Only schedule if there is no active fallback task.
        guard authoritativeIdleFallbackTask == nil else { return }
        authoritativeIdleFallbackGeneration &+= 1
        let currentGeneration = authoritativeIdleFallbackGeneration
        let timeout = authoritativeTurnIdleFallbackSeconds
        authoritativeIdleFallbackTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.handleAuthoritativeIdleFallbackFired(generation: currentGeneration)
        }
    }

    private func handleAuthoritativeIdleFallbackFired(generation: UInt64) {
        // Ignore stale firings from superseded tasks.
        guard generation == authoritativeIdleFallbackGeneration else { return }
        authoritativeIdleFallbackTask = nil
        guard !deferredCompletions.isEmpty else { return }
        emitSemanticUncertainty("Provider completion recovery")
        let completion = deferredCompletions.removeFirst()
        writeRawEventLogRecord(kind: "lifecycle.idleFallback", payload: [
            "executionID": completion.executionID.uuidString,
            "status": String(describing: completion.status)
        ] as [String: Any])
        emitCompletion(completion)
        scheduleAuthoritativeIdleFallbackIfNeeded()
    }

    /// Cancels and clears all authoritative lifecycle state. Called during shutdown/EOF.
    /// Preserves the stored turn status (e.g. `.completed`) rather than overwriting it
    /// with `.failed`, since the result was already observed.
    private func cancelAuthoritativeLifecycleState() {
        authoritativeIdleFallbackTask?.cancel()
        authoritativeIdleFallbackTask = nil
        // Emit deferred completions with their original status — the result/message_stop
        // already established the correct turn outcome; only idle was missing.
        let completions = deferredCompletions
        deferredCompletions.removeAll()
        for completion in completions {
            emitSemanticUncertainty("Provider completion recovery")
            emitCompletion(completion)
        }
    }

    /// Preserve negative evidence before transport/UI suppression, on the qualified first-party
    /// Agent Mode path only. Existing compatible and prompt-only event streams stay unchanged.
    private func emitSemanticUncertainty(_ reason: String) {
        guard config.runtimeVariant == .standard, config.toolContext == .agentRun else { return }
        emit(.stream(AIStreamResult(type: "event", text: reason)))
    }

    /// First-party message attribution is transport-owned. Output shape, unknown notifications
    /// and malformed payload evidence are owned by the ordinary translator in both entry points.
    private static func hasUnattributedAssistantMessage(_ payload: [String: Any]) -> Bool {
        switch payload["type"] as? String {
        case "assistant", "message":
            let message = (payload["message"] as? [String: Any]) ?? payload
            guard let messageID = message["id"] as? String, !messageID.isEmpty else { return true }
            return payload["parent_tool_use_id"] as? String != nil || payload["parentToolUseId"] as? String != nil
        case "stream_event":
            guard let event = payload["event"] as? [String: Any], event["type"] as? String == "message_start" else { return false }
            guard let message = event["message"] as? [String: Any],
                  let messageID = message["id"] as? String, !messageID.isEmpty
            else { return true }
            return false
        default:
            return false
        }
    }

    package func shouldSuppressUserFacingStreamResult(_ result: RepoPromptDomainRuntime.AIStreamResult) -> Bool {
        // Reasoning is forwarded to Agent Mode as runtime-only status preview data.
        // Transcript suppression belongs in the view-model layer, not at this transport boundary.
        // Suppress Claude background task lifecycle notifications (task_started /
        // task_notification).  These are infrastructure-level events that Claude
        // processes internally; surfacing them in the transcript prematurely ends
        // the active assistant streaming segment (via endActiveAssistantSegment)
        // which makes the UI appear as if the turn completed while it is still
        // running.
        if result.type == "system", let text = result.text,
           text.hasPrefix("Task started") || text.hasPrefix("Task update")
        {
            return true
        }
        guard result.type == "error",
              let text = result.text,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return false
        }
        return host.shouldSuppressAbortArtifact(text)
    }

    /// Extracts tools and MCP server statuses from a `system/init` stream payload.
    /// Returns `nil` if the payload is not a `system/init` event.
    private static func parseSystemInitFields(from payload: [String: Any]) -> (tools: [String], mcpStatuses: [String: String])? {
        guard (payload["type"] as? String) == "system",
              ((payload["subtype"] as? String)?.lowercased() == "init")
        else {
            return nil
        }

        let tools = (payload["tools"] as? [String]) ?? []
        var mcpStatuses: [String: String] = [:]
        if let mcpServers = payload["mcp_servers"] as? [[String: Any]] {
            for server in mcpServers {
                guard let name = server["name"] as? String,
                      !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else {
                    continue
                }
                let status = (server["status"] as? String) ?? ""
                mcpStatuses[name] = status
            }
        }
        return (tools: tools, mcpStatuses: mcpStatuses)
    }

    // MARK: - Runtime init aggregation helpers

    /// Builds and emits a merged `RuntimeInitStatus` from all available sources.
    /// Deduplicates against the last emitted status.
    private func publishRuntimeInitIfChanged() {
        let status = RuntimeInitStatus(
            sessionID: sessionID,
            tools: latestRuntimeInitTools,
            mcpServerStatuses: latestRuntimeInitMcpServerStatuses,
            initializeResponse: initializeResponseSnapshot,
            autoCompactWindowTokens: launchAutoCompactWindowTokens,
            supportsCooperativeSteering: correlation.supportsCooperativeSteering
        )
        guard status != lastEmittedRuntimeInitStatus else { return }
        lastEmittedRuntimeInitStatus = status
        emit(.runtimeInit(status))
    }

    /// Best-effort parser for the initialize control response.
    /// Malformed entries are skipped; missing fields become nil/empty.
    /// Compatible backends run the same CLI, so the model list it reports does not describe what they serve.
    package static func parseInitializeResponseSnapshot(
        from response: [String: Any],
        variant: ClaudeCodeRuntimeVariant = .standard
    ) -> RuntimeInitStatus.InitializeResponseSnapshot {
        let commands: [RuntimeInitStatus.InitializeResponseSnapshot.Command] = if let rawCommands = response["commands"] as? [[String: Any]] {
            rawCommands.compactMap { cmd in
                guard let name = cmd["name"] as? String, !name.isEmpty else { return nil }
                return .init(
                    name: name,
                    description: (cmd["description"] as? String) ?? "",
                    argumentHint: (cmd["argumentHint"] as? String) ?? "",
                    builtin: (cmd["builtin"] as? Bool) == true
                )
            }
        } else {
            []
        }

        let agents: [RuntimeInitStatus.InitializeResponseSnapshot.Agent] = if let rawAgents = response["agents"] as? [[String: Any]] {
            rawAgents.compactMap { agent in
                guard let name = agent["name"] as? String, !name.isEmpty else { return nil }
                return .init(
                    name: name,
                    description: (agent["description"] as? String) ?? "",
                    model: agent["model"] as? String
                )
            }
        } else {
            []
        }

        let account: RuntimeInitStatus.InitializeResponseSnapshot.Account? = if let rawAccount = response["account"] as? [String: Any] {
            .init(
                email: rawAccount["email"] as? String,
                organization: rawAccount["organization"] as? String,
                subscriptionType: rawAccount["subscriptionType"] as? String,
                tokenSource: rawAccount["tokenSource"] as? String,
                apiKeySource: rawAccount["apiKeySource"] as? String,
                apiProvider: rawAccount["apiProvider"] as? String
            )
        } else {
            nil
        }

        return .init(
            commands: commands,
            agents: agents,
            outputStyle: response["output_style"] as? String,
            availableOutputStyles: (response["available_output_styles"] as? [String]) ?? [],
            account: account,
            pid: response["pid"] as? Int,
            modelsJSON: variant == .standard ? Self.canonicalJSONString(from: response["models"]) : nil,
            fastModeStateJSON: Self.canonicalJSONString(from: response["fast_mode_state"])
        )
    }

    /// Returns a stable canonical JSON string for a value, or nil if the value is nil/not serializable.
    private static func canonicalJSONString(from value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard JSONSerialization.isValidJSONObject(["v": value]) else { return nil }
        guard let data = try? JSONSerialization.data(
            withJSONObject: value,
            options: [.sortedKeys, .fragmentsAllowed]
        ) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func firstSessionIdentifier(in payload: [String: Any]) -> String? {
        if let sessionID = payload["session_id"] as? String {
            return sessionID
        }
        if let sessionID = payload["sessionId"] as? String {
            return sessionID
        }
        return nil
    }

    private func determineTurnStatus(from payload: [String: Any], stopReasonHint: String? = nil) -> TurnStatus {
        let subtype = ((payload["subtype"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let stopReason = ((payload["stop_reason"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // If we recently sent an interrupt control request for this turn,
        // any error_during_execution result is an abort side effect, not a real failure.
        if turnWasInterrupted {
            turnWasInterrupted = false
            return .cancelled
        }

        if Self.isCancelledTurnSignal(subtype)
            || Self.isCancelledTurnSignal(stopReason)
            || Self.isCancelledTurnSignal(stopReasonHint)
        {
            return .cancelled
        }
        if let streamEvent = payload["event"] as? [String: Any],
           let delta = streamEvent["delta"] as? [String: Any],
           let nestedStopReason = (delta["stop_reason"] as? String),
           Self.isCancelledTurnSignal(nestedStopReason)
        {
            return .cancelled
        }

        let resultErrors = Self.extractResultErrors(from: payload)
        if resultErrors.contains(where: { Self.isCancelledTurnSignal($0) }) {
            return .cancelled
        }

        if let failure = ClaudeCompatibleProviderRuntimeBridge.classifySizeFailure(payload, conversationID: sessionID) {
            return .claudeSizeFailure(failure)
        }
        if (payload["is_error"] as? Bool) == true
            || subtype.contains("error")
            || !resultErrors.isEmpty
        {
            return .failed
        }
        return .completed
    }

    #if DEBUG
        /// In-memory transport for deterministic control-ACK/write races; never starts a provider.
        package func test_handleConfigurationStdoutChunk(_ data: Data) async {
            await handleStdoutChunk(data, lifetime: configurationLifetime)
        }

        package func test_handleStdoutEOF() async {
            await handleStdoutEOF(lifetime: configurationLifetime)
        }

        /// Exercises the real interrupt body without claiming the fake owns an OS process.
        package func test_interruptRunningTurn(reason: String) async -> InterruptOutcome {
            guard hasActiveSession else { return .failed }
            return await interruptRunningTurn(reason: reason)
        }

        package func test_installConfigurationTransport(
            initialized: Bool = true,
            controlRequest: (@Sendable ([String: Any]) async throws -> [String: Any])? = { _ in [:] },
            write: @escaping @Sendable (Data) throws -> Void
        ) async {
            if let shutdownTask {
                await shutdownTask.value
                self.shutdownTask = nil
            }
            precondition(process == nil)
            configurationLifetime = UUID()
            latestFlagSettingsIntentGeneration = 0
            flagSettingsRequestGeneration = 0
            appliedConfigurationProof = nil
            requestedConfiguration = nil
            initialFlagSettingsRequest = nil
            isShuttingDown = false
            configurationTestInputClosed = false
            pendingPermissionRequests.removeAll()
            permissionReceiptByNativeID.removeAll()
            clearTurnIDQueue()
            isInitialized = initialized
            hasCompletedInitialFlagSettings = initialized
            sessionID = "application-proof-session"
            configurationTestControlRequest = controlRequest
            configurationTestWrite = write
        }

        /// Hold the actual shutdown producer before its final PID/configuration/event cleanup.
        package func test_setBeforeShutdownCompletion(_ action: @escaping @Sendable () async -> Void) {
            configurationTestBeforeShutdownCompletion = action
        }

        package func test_setBeforeApplicationErrorReturn(_ action: @escaping @Sendable () async -> Void) {
            configurationTestBeforeApplicationErrorReturn = action
        }

        /// Pauses at controller entry, before the non-suspending proof-check/write segment.
        package func test_setBeforeConfigurationSend(_ beforeSend: @escaping @Sendable () async -> Void) {
            configurationTestBeforeProofSend = beforeSend
        }

        /// Exercises the real codec, request correlation, and success/error continuation path.
        package func test_receiveConfigurationResponseLine(_ line: Data) async {
            await handleLine(line)
        }

        package func test_setConfigurationControlRequest(
            _ controlRequest: @escaping @Sendable ([String: Any]) async throws -> [String: Any]
        ) {
            configurationTestControlRequest = controlRequest
        }

        package func test_determineTurnStatus(payload: [String: Any], stopReasonHint: String? = nil) -> TurnStatus {
            determineTurnStatus(from: payload, stopReasonHint: stopReasonHint)
        }

        package func test_setTurnWasInterrupted(_ value: Bool) {
            turnWasInterrupted = value
        }

        package func test_effectiveLaunchEnvironment(
            base: [String: String],
            resolverOverrides: [String: String] = [:],
            resolverRemovedKeys: Set<String> = []
        ) -> [String: String] {
            effectiveLaunchEnvironment(
                base: base,
                resolverOverrides: resolverOverrides,
                resolverRemovedKeys: resolverRemovedKeys
            )
        }

        package func test_liveFlagSettingsRequiresProcessRestart(
            activeLaunchEnvironment: ClaudeCompatiblePluginLaunchEnvironment,
            nextLaunchEnvironment: ClaudeCompatiblePluginLaunchEnvironment
        ) -> Bool {
            activeLaunchEnvironmentSignature = LaunchEnvironmentSignature(activeLaunchEnvironment)
            return liveFlagSettingsRequiresProcessRestart(for: nextLaunchEnvironment)
        }

        /// Build the initialize control request payload for testing.
        package func test_buildInitializeRequest(systemPromptOverride: String? = nil) -> [String: Any] {
            Self.buildInitializeRequest(systemPromptOverride: systemPromptOverride)
        }

        /// Build the initial flag-settings control request payload for testing.
        package func test_buildApplyFlagSettingsRequest(
            model: String? = nil,
            effortLevel: ClaudeCodeEffortLevel? = nil
        ) -> [String: Any]? {
            buildApplyFlagSettingsRequest(model: model, effortLevel: effortLevel)
        }

        package func test_resolveApplyFlagSettingsRequest(
            model: String? = nil,
            effortLevel: ClaudeCodeEffortLevel? = nil
        ) async throws -> [String: Any]? {
            try await resolveLaunchFlagSettings(model: model, effortLevel: effortLevel).request
        }

        /// Build the initial permission-mode control request payload for testing.
        package func test_buildSetPermissionModeRequest(permissionMode: String? = nil) -> [String: Any]? {
            Self.buildSetPermissionModeRequest(permissionMode: permissionMode ?? config.permissionMode)
        }

        /// Build CLI arguments for testing (verifies prompt flags are absent).
        package func test_buildArguments(
            existingSessionID: String?,
            model: String?
        ) -> [String] {
            buildArguments(existingSessionID: existingSessionID, model: model)
        }

        @discardableResult
        package func test_beginTurnTracking() -> UUID {
            beginTurnTracking()
        }

        package func test_handleControlRequest(
            requestID: String,
            subtype: String,
            request: [String: Any]
        ) {
            handleControlRequest(
                ClaudeSDKProtocolCodec.ControlRequest(
                    requestID: requestID,
                    request: request,
                    subtype: subtype
                )
            )
        }
    #endif

    private static func extractResultErrors(from payload: [String: Any]) -> [String] {
        guard let errors = payload["errors"] as? [Any] else { return [] }
        return errors.compactMap { entry in
            switch entry {
            case let text as String:
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            case let object as [String: Any]:
                let message = (object["message"] as? String) ?? (object["error"] as? String)
                let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return trimmed.isEmpty ? nil : trimmed
            default:
                return nil
            }
        }
    }

    private static func isCancelledTurnSignal(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty
        else {
            return false
        }
        return value.contains("interrupt")
            || value.contains("cancel")
            || value.contains("aborted")
            || value.contains("request was aborted")
    }

    private static func permissionToolName(from payload: [String: Any]) -> String {
        (payload["tool_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func isFullAccess(_ mode: String) -> Bool {
        mode.caseInsensitiveCompare("bypassPermissions") == .orderedSame
    }

    private static func canAutoApprovePermission(for toolName: String) -> Bool {
        switch toolName.lowercased() {
        case "", "askuserquestion", "exitplanmode": false
        default: true
        }
    }

    private func handleControlRequest(_ request: ClaudeSDKProtocolCodec.ControlRequest) {
        guard !isShuttingDown, idleRetirement.admitWork() else { return }
        // Tool/interaction intent remains activity even when existing policy auto-approves it,
        // cannot build a UI approval, or rejects an unknown subtype. Authority is unchanged.
        emitSemanticUncertainty("Provider control request")
        writeRawEventLogRecord(kind: "control.request.received", payload: [
            "requestID": request.requestID,
            "subtype": request.subtype,
            "request": request.request
        ] as [String: Any])
        switch request.subtype {
        case "can_use_tool":
            // An approval may be the first evidence of a provider-started execution.
            let previousProviderTurnID = correlation.providerTurnID
            try? correlation.observeActivity([:])
            if let providerID = correlation.providerTurnID, providerID != previousProviderTurnID {
                emit(.providerTurnStarted(turnID: providerID))
            }
            let payload = request.request
            if let receipt = permissionReceiptByNativeID[request.requestID] {
                // Control-error recovery may replay the same still-pending permission.
                // Preserve that receipt, but never authorize changed content with it.
                if let pending = pendingPermissionRequests[receipt],
                   let original = try? JSONSerialization.data(withJSONObject: pending.request, options: [.sortedKeys]),
                   let incoming = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
                   original == incoming
                {
                    emit(.approvalRequest(buildApprovalRequest(from: request, responseReceipt: receipt)))
                    return
                }
                permissionReceiptByNativeID.removeValue(forKey: request.requestID)
                if pendingPermissionRequests.removeValue(forKey: receipt) != nil {
                    emit(.approvalCancelled(requestID: receipt))
                }
            }
            let toolName = Self.permissionToolName(from: payload)
            if !permissionIntent.withLock({ $0.policy.requiresRestart }),
               let repoPromptMatch = host.repoPromptPermissionMatch(toolName: toolName, requestPayload: payload)
            {
                do {
                    let allowResponse = Self.allowPermissionResponsePayload(pendingRequest: payload)
                    writeRawEventLogRecord(kind: "approval.autoApprove.repoPrompt", payload: [
                        "requestID": request.requestID,
                        "toolName": toolName,
                        "matchSource": repoPromptMatch.source,
                        "normalizedToolName": repoPromptMatch.normalizedToolName ?? NSNull(),
                        "serverIdentifier": repoPromptMatch.serverIdentifier ?? NSNull(),
                        "response": allowResponse
                    ] as [String: Any])
                    let encoded = try ClaudeSDKProtocolCodec.encodeControlResponseSuccess(
                        requestID: request.requestID,
                        response: allowResponse
                    )
                    try sendLine(encoded, shutdownOnFailure: false)
                } catch {
                    failProtocolAndShutdownSoon(
                        message: "Failed auto-approving RepoPrompt Claude permission request: \(error.localizedDescription)"
                    )
                }
                return
            }
            let receipt = UUID().uuidString
            let approval = buildApprovalRequest(from: request, responseReceipt: receipt)
            permissionReceiptByNativeID[request.requestID] = receipt
            pendingPermissionRequests[receipt] = PendingPermissionRequest(
                requestID: request.requestID,
                request: payload,
                permissionRevision: permissionIntent.withLock { $0.revision }
            )
            writeRawEventLogRecord(kind: "approval.request.emitted", payload: [
                "requestID": request.requestID,
                "responseReceipt": receipt,
                "toolName": toolName,
                "kind": String(describing: approval.kind)
            ] as [String: Any])
            emit(.approvalRequest(approval))
        default:
            do {
                let encoded = try ClaudeSDKProtocolCodec.encodeControlResponseError(
                    requestID: request.requestID,
                    error: "Unsupported control request subtype: \(request.subtype)"
                )
                try sendLine(encoded, shutdownOnFailure: false)
            } catch {
                failProtocolAndShutdownSoon(
                    message: "Failed replying to unsupported Claude control request (\(request.subtype)): \(error.localizedDescription)"
                )
            }
        }
    }

    private func handleControlCancelRequest(requestID: String) {
        writeRawEventLogRecord(kind: "control.request.cancelled", payload: ["requestID": requestID])
        if let receipt = permissionReceiptByNativeID.removeValue(forKey: requestID),
           pendingPermissionRequests.removeValue(forKey: receipt) != nil
        {
            emit(.approvalCancelled(requestID: receipt))
        }
    }

    private func handleControlResponse(_ response: ClaudeSDKProtocolCodec.ControlResponse) {
        guard let continuation = pendingControlRequests.removeValue(forKey: response.requestID) else {
            return
        }
        if let timeoutTask = pendingControlRequestTimeoutTasks.removeValue(forKey: response.requestID) {
            timeoutTask.cancel()
        }
        writeRawEventLogRecord(kind: "control.response.received", payload: [
            "requestID": response.requestID,
            "subtype": response.subtype,
            "error": response.error ?? NSNull(),
            "pendingPermissionRequestsCount": response.pendingPermissionRequests.count
        ] as [String: Any])
        switch response.subtype {
        case "success":
            continuation.resume(returning: response.response ?? [:])
        case "error":
            let message = response.error ?? "Unknown Claude control error"
            continuation.resume(throwing: ControllerError.invalidControlResponse(message))
            for pending in response.pendingPermissionRequests {
                guard let requestID = pending["request_id"] as? String,
                      let request = pending["request"] as? [String: Any]
                else {
                    continue
                }
                let synthesized = ClaudeSDKProtocolCodec.ControlRequest(
                    requestID: requestID,
                    request: request,
                    subtype: (request["subtype"] as? String) ?? ""
                )
                handleControlRequest(synthesized)
            }
        default:
            continuation.resume(throwing: ControllerError.invalidControlResponse("Unsupported subtype: \(response.subtype)"))
        }
    }

    private func handleStdoutEOF(lifetime: UUID) async {
        guard lifetime == configurationLifetime, !isShuttingDown else { return }
        pendingPermissionRequests.removeAll()
        permissionReceiptByNativeID.removeAll()
        writeRawEventLogRecord(kind: "process.stdoutEOF")
        var remainingLines: [Data] = []
        stdoutFramer.flush { line in
            remainingLines.append(line)
        }
        for line in remainingLines {
            await handleLine(line)
            guard lifetime == configurationLifetime, !isShuttingDown else { return }
        }
        failPendingControlRequests(with: ControllerError.processNotRunning)
        cancelAuthoritativeLifecycleState()
        isInitialized = false
        hasCompletedInitialFlagSettings = false
        let staleIDs = drainAllTurnIDs()
        if !staleIDs.isEmpty {
            emit(.error("Claude process exited unexpectedly."))
            for id in staleIDs {
                emit(.turnCompleted(turnID: id, status: .failed))
            }
        }
        // A closed stdout is not proof of process exit. Keep the process until
        // shutdown joins its observer and retires the pipes and PID registration.
        if process != nil {
            await shutdown()
        } else {
            finishEventsStreamIfNeeded()
        }
    }

    private func failPendingControlRequests(with error: Error) {
        let pending = pendingControlRequests
        pendingControlRequests.removeAll()
        let timeoutTasks = pendingControlRequestTimeoutTasks
        pendingControlRequestTimeoutTasks.removeAll()
        for timeoutTask in timeoutTasks.values {
            timeoutTask.cancel()
        }
        for continuation in pending.values {
            continuation.resume(throwing: error)
        }
    }

    private func handleControlRequestTimeout(requestID: String) {
        guard let continuation = pendingControlRequests.removeValue(forKey: requestID) else {
            pendingControlRequestTimeoutTasks.removeValue(forKey: requestID)?.cancel()
            return
        }
        pendingControlRequestTimeoutTasks.removeValue(forKey: requestID)?.cancel()
        continuation.resume(throwing: ControllerError.controlRequestTimedOut(requestID: requestID))
    }

    private func finishEventsStreamIfNeeded() {
        eventsContinuation?.finish()
        eventsContinuation = nil
    }

    private static func makeEventsStream() -> (stream: AsyncStream<Event>, continuation: AsyncStream<Event>.Continuation) {
        var capturedContinuation: AsyncStream<Event>.Continuation?
        let stream = AsyncStream<Event> { continuation in
            capturedContinuation = continuation
        }
        guard let continuation = capturedContinuation else {
            fatalError("Failed to initialize Claude events stream continuation")
        }
        return (stream, continuation)
    }

    /// Non-empty system-prompt suffix that makes the CLI emit its interactive `You are Claude Code…`
    /// identity preamble instead of the Agent SDK `You are a Claude agent…` form. z.ai (GLM)
    /// selectively rejects the Agent SDK self-identification under peak load with a misleading 529
    /// `overloaded` that exhausts the CLI's retry budget and fails the run; the interactive form is
    /// never shed. Empty/whitespace-only values are ignored by the CLI, so this must be a real token,
    /// and it deliberately avoids the trigger words ("Claude"/"Anthropic"/"agent"/"SDK") so it cannot
    /// reintroduce the shedding. See https://github.com/repoprompt/repoprompt-ce/issues/295.
    private static let glmZAIAppendSystemPrompt = "Running within RepoPrompt CE."

    private func buildArguments(
        existingSessionID: String?,
        model: String?
    ) -> [String] {
        var args: [String] = [
            "-p",
            "--verbose",
            "--output-format", "stream-json",
            "--input-format", "stream-json"
        ]

        args.append(contentsOf: ["--permission-prompt-tool", "stdio"])

        // GLM/z.ai sheds requests carrying the Agent SDK identity preamble under load (see #295).
        // Any non-empty --append-system-prompt flips the CLI onto the never-shed "Claude Code" preamble.
        if config.runtimeVariant == .glm {
            args.append(contentsOf: ["--append-system-prompt", Self.glmZAIAppendSystemPrompt])
        }

        if let existingSessionID, !existingSessionID.isEmpty {
            args.append(contentsOf: ["--resume", existingSessionID])
            // RepoPrompt instructions are delivered in provider-bound user messages,
            // so CLI prompt flags remain unused on both fresh starts and resumes.
        }

        if Self.isFullAccess(config.permissionMode) {
            args.append("--allow-dangerously-skip-permissions")
        }
        if let configURL {
            args.append(contentsOf: ["--mcp-config", configURL.path])
            if config.mcpStrictMode {
                args.append("--strict-mcp-config")
            }
        }
        if !config.disallowedBuiltInTools.isEmpty {
            args.append(contentsOf: ["--disallowedTools", config.disallowedBuiltInTools.joined(separator: ",")])
        }
        return args
    }

    private func buildApprovalRequest(from request: ClaudeSDKProtocolCodec.ControlRequest, responseReceipt: String) -> AgentApprovalRequest {
        let payload = request.request
        let toolName = Self.permissionToolName(from: payload)
        let input = payload["input"] as? [String: Any] ?? [:]
        let blockedPath = payload["blocked_path"] as? String
        let decisionReason = payload["decision_reason"] as? String
        let description = payload["description"] as? String
        let toolUseID = (payload["tool_use_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let command = (input["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTool = toolName.lowercased()
        let kind: AgentApprovalKind = normalizedTool.contains("bash") || normalizedTool.contains("shell")
            ? .commandExecution
            : .fileChange

        let threadID = sessionID ?? "claude:\(tabID.uuidString.lowercased())"
        let turnID = "turn:\(runID.uuidString.lowercased())"
        let itemID = (toolUseID?.isEmpty == false ? toolUseID! : request.requestID)

        let approvalID = AgentApprovalRequest.stableID(
            requestID: .claudeControl(responseReceipt),
            method: "control/can_use_tool",
            kind: kind,
            threadID: threadID,
            turnID: turnID,
            itemID: itemID
        )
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
        appendDetail(label: "Tool", value: toolName.isEmpty ? "tool" : toolName, isCode: true)
        if let command, !command.isEmpty {
            appendDetail(label: "Command", value: command, isCode: true)
        }
        if let blockedPath, !blockedPath.isEmpty {
            appendDetail(label: "Blocked Path", value: blockedPath, isCode: true)
        }
        if let decisionReason, !decisionReason.isEmpty {
            appendDetail(label: "Reason", value: decisionReason)
        }
        if let description, !description.isEmpty {
            appendDetail(label: "Description", value: description)
        }

        let allowsSessionScope = permissionIntent.withLock { $0.policy.allowsSessionToolGrants }
            && Self.canAutoApprovePermission(for: toolName)
        return AgentApprovalRequest(
            id: approvalID,
            requestID: .claudeControl(responseReceipt),
            method: "control/can_use_tool",
            kind: kind,
            threadID: threadID,
            turnID: turnID,
            itemID: itemID,
            reason: decisionReason,
            command: command,
            cwd: workspacePath,
            grantRoot: blockedPath,
            sessionApprovalScope: allowsSessionScope ? .toolSession : .oneTime,
            details: details
        )
    }

    private func permissionResponsePayload(
        decision: AgentApprovalDecision,
        pendingRequest: [String: Any]
    ) -> [String: Any] {
        switch decision {
        case .accept, .acceptForSession, .acceptWithExecpolicyAmendment:
            Self.allowPermissionResponsePayload(pendingRequest: pendingRequest)
        case .decline:
            [
                "behavior": "deny",
                "message": "Permission denied by user."
            ]
        case .cancel:
            [
                "behavior": "deny",
                "message": "Permission cancelled by user.",
                "interrupt": true
            ]
        }
    }

    package nonisolated static func allowPermissionResponsePayload(pendingRequest: [String: Any]) -> [String: Any] {
        var payload: [String: Any] = ["behavior": "allow"]
        payload["updatedInput"] = pendingRequest["input"] as? [String: Any] ?? [:]
        if let toolUseID = (pendingRequest["tool_use_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !toolUseID.isEmpty
        {
            payload["toolUseID"] = toolUseID
        }
        return payload
    }

    private func resolvedWorkingDirectory() -> String {
        let trimmedWorkspace = workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedWorkspace, !trimmedWorkspace.isEmpty {
            return trimmedWorkspace
        }
        return FileManager.default.homeDirectoryForCurrentUser.path
    }

    private func registerExpectedAgentPIDIfNeeded(_ pid: pid_t, registrar suppliedRegistrar: ExpectedAgentPIDRegistrar?) async {
        guard config.toolContext == .agentRun,
              let clientName = host.expectedAgentClientName(for: config.runtimeVariant)
        else {
            return
        }
        let host = host
        let runID = runID
        let registrar = suppliedRegistrar ?? ExpectedAgentPIDRegistrar(
            register: { pid, name, run in await host.registerExpectedAgentPID(pid, clientName: name, runID: run) },
            clear: { pid, name, run in await host.clearExpectedAgentPID(pid, clientName: name, runID: run) }
        )
        let task = Task { await registrar.register(pid, clientName, runID) }
        let origin = ExpectedAgentPIDRegistration(pid: pid, clientName: clientName, registrar: registrar, registration: task)
        registeredExpectedAgentPID = origin
        await task.value
        // Shutdown owns clearance after the original process is reaped. It joins
        // this producer; awaiting shutdown here would make that join cyclic.
        if isShuttingDown { return }
        if config.enableDebugLogging {
            print("[ClaudeNativeSession] Registered expected MCP parent PID \(pid) for \(clientName) runID=\(runID.uuidString)")
        }
    }

    private func clearExpectedAgentPIDIfNeeded() async {
        guard let origin = registeredExpectedAgentPID else { return }
        let runID = runID
        let cleanup: Task<Void, Never>
        if let existing = origin.cleanup {
            cleanup = existing
        } else {
            cleanup = Task {
                await origin.registration.value
                await origin.registrar.clear(origin.pid, origin.clientName, runID)
            }
            if registeredExpectedAgentPID?.id == origin.id {
                registeredExpectedAgentPID?.cleanup = cleanup
            }
        }
        await cleanup.value
        if registeredExpectedAgentPID?.id == origin.id {
            registeredExpectedAgentPID = nil
        }
        if config.enableDebugLogging {
            print("[ClaudeNativeSession] Cleared expected MCP parent PID for \(origin.clientName) runID=\(runID.uuidString)")
        }
    }

    private func failProtocolAndShutdownSoon(message: String) {
        Task { await self.failProtocolAndShutdown(message: message) }
    }

    private func failProtocolAndShutdown(message: String) async {
        guard !isShuttingDown else { return }
        writeRawEventLogRecord(kind: "session.failProtocol", payload: ["message": message])
        emit(.error(message))
        cancelAuthoritativeLifecycleState()
        let staleIDs = drainAllTurnIDs()
        if !staleIDs.isEmpty {
            for id in staleIDs {
                emit(.turnCompleted(turnID: id, status: .failed))
            }
        }
        await shutdown()
    }

    private func resolvedLaunchEnvironment(
        resolverOverrides: [String: String],
        resolverRemovedKeys: Set<String>
    ) async -> [String: String] {
        let result = await ProcessEnvironmentBuilder.build(
            ProcessEnvironmentRequest(
                purpose: .claudeNative,
                additionalRemovedKeys: ["NODE_OPTIONS"],
                enableDebugLogging: config.enableDebugLogging
            )
        )
        let filtered = await host.filterEnvironment(result.environment, variant: config.runtimeVariant)
        return effectiveLaunchEnvironment(
            base: filtered,
            resolverOverrides: resolverOverrides,
            resolverRemovedKeys: resolverRemovedKeys
        )
    }

    private func effectiveLaunchEnvironment(
        base: [String: String],
        resolverOverrides: [String: String],
        resolverRemovedKeys: Set<String> = []
    ) -> [String: String] {
        var env = base
        if env["CLAUDE_CODE_ENTRYPOINT"].map({ !$0.isEmpty }) != true {
            env["CLAUDE_CODE_ENTRYPOINT"] = "sdk-ts"
        }
        // Disable claude.ai web connector MCP servers unconditionally unless a Claude-specific override says otherwise.
        env["ENABLE_CLAUDEAI_MCP_SERVERS"] = "false"
        // Disable ToolSearch unless explicitly opted in.
        if !config.toolSearchEnabled {
            env["ENABLE_TOOL_SEARCH"] = "false"
        }
        for (key, value) in host.processEnvironmentOverrides(for: config.toolContext) {
            env[key] = value
        }
        for (key, value) in resolverOverrides {
            env[key] = value
        }
        let sanitized = ProcessEnvironmentSanitizer.sanitizedForChildLaunch(
            env,
            additionalRemovedKeys: Set(["NODE_OPTIONS"]).union(resolverRemovedKeys)
        )
        return host.mergeCurrentCarrier(into: sanitized)
    }

    private func recordObservedSessionID(_ candidate: String?) {
        guard let candidate = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !candidate.isEmpty
        else {
            return
        }
        let changed = (sessionID != candidate)
        sessionID = candidate
        ensureRawEventLogFileReadyIfNeeded(sessionIDHint: candidate)
        if changed {
            publishRuntimeInitIfChanged()
        }
    }

    private static func normalizedSessionIdentifier(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return "unknown-session" }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let scalars = trimmed.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(scalar) : "_"
        }
        let normalized = String(scalars)
        return normalized.isEmpty ? "unknown-session" : normalized
    }

    private func ensureRawEventLogFileReadyIfNeeded(sessionIDHint: String?) {
        guard rawEventFileLoggingEnabled else { return }
        let effectiveSessionID = Self.normalizedSessionIdentifier(sessionIDHint ?? sessionID ?? tabID.uuidString)
        if rawEventLogFileURL != nil, rawEventLogFileSessionID == effectiveSessionID {
            return
        }
        guard let fileURL = host.makeRawEventLogFileURL(workspacePath: workspacePath, sessionID: effectiveSessionID) else {
            return
        }
        rawEventLogFileURL = fileURL
        rawEventLogFileSessionID = effectiveSessionID
        hasWrittenRawEventLogHeader = false
        host.recordLastRawEventLogFileURL(fileURL)
    }

    private func appendRawEventLogRecord(_ record: [String: Any]) {
        guard rawEventFileLoggingEnabled else { return }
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

    @inline(__always)
    private func writeRawEventLogRecord(kind: String, payload: @autoclosure () -> Any? = nil) {
        #if DEBUG
            guard rawEventFileLoggingEnabled else { return }
            let sessionHint = sessionID ?? rawEventLogFileSessionID
            ensureRawEventLogFileReadyIfNeeded(sessionIDHint: sessionHint)
            guard rawEventLogFileURL != nil else { return }
            let loggedSessionID = sessionID ?? rawEventLogFileSessionID ?? ""
            if !hasWrittenRawEventLogHeader {
                hasWrittenRawEventLogHeader = true
                appendRawEventLogRecord([
                    "kind": "session.header",
                    "timestamp": Self.rawEventTimestampFormatter.string(from: Date()),
                    "runID": runID.uuidString,
                    "tabID": tabID.uuidString,
                    "windowID": windowID,
                    "workspacePath": workspacePath ?? "",
                    "sessionID": loggedSessionID
                ])
            }
            var record: [String: Any] = [
                "kind": kind,
                "timestamp": Self.rawEventTimestampFormatter.string(from: Date()),
                "runID": runID.uuidString,
                "tabID": tabID.uuidString,
                "windowID": windowID,
                "sessionID": loggedSessionID
            ]
            if let payload = payload() {
                if JSONSerialization.isValidJSONObject(payload) {
                    record["payload"] = payload
                } else {
                    record["payloadDebugDescription"] = String(describing: payload)
                }
            }
            appendRawEventLogRecord(record)
        #endif
    }

    /// Maximum bytes to include verbatim in raw event log records.
    /// Larger payloads are sampled (prefix only) to avoid bloating log files and memory.
    private static let maxLogRecordTextBytes = 64 * 1024 // 64 KB

    private func lineRecordPayload(from data: Data) -> [String: Any] {
        let effectiveData = data.count <= Self.maxLogRecordTextBytes ? data : data.prefix(Self.maxLogRecordTextBytes)
        let truncated = data.count > Self.maxLogRecordTextBytes
        if let text = String(data: effectiveData, encoding: .utf8) {
            var result: [String: Any] = [
                "encoding": "utf8",
                "byteCount": data.count,
                "text": text
            ]
            if truncated { result["truncated"] = true }
            return result
        }
        return [
            "encoding": "base64",
            "byteCount": data.count,
            "base64": effectiveData.base64EncodedString(),
            "truncated": truncated
        ]
    }

    private func streamResultLogPayload(_ result: AIStreamResult) -> [String: Any] {
        var payload: [String: Any] = [
            "type": result.type,
            "text": result.text ?? NSNull(),
            "reasoning": result.reasoning ?? NSNull(),
            "toolName": result.toolName ?? NSNull(),
            "toolInvocationID": result.toolInvocationID?.uuidString ?? NSNull(),
            "toolIsError": result.toolIsError ?? NSNull(),
            "promptTokens": result.promptTokens ?? NSNull(),
            "completionTokens": result.completionTokens ?? NSNull(),
            "contextUsedTokens": result.contextUsedTokens ?? NSNull(),
            "providerSessionID": result.providerSessionID ?? NSNull(),
            "stopReason": result.stopReason ?? NSNull()
        ]
        if let toolArgsJSON = result.toolArgsJSON {
            payload["toolArgsJSON"] = toolArgsJSON
        }
        if let toolResultJSON = result.toolResultJSON {
            payload["toolResultJSON"] = toolResultJSON
        }
        return payload
    }

    private func makeControlRequestID() -> String {
        let value = nextControlRequestID
        nextControlRequestID += 1
        return "rp-claude-\(value)"
    }

    @discardableResult
    private func beginTurnTracking() -> UUID {
        let id = UUID()
        correlation.register(id)
        return id
    }

    // MARK: - Legacy positional settlement

    /// Unresolved host inputs only; deferred completions have their own resolved owner.
    private var hasPendingTurnIDs: Bool {
        correlation.hasOutstanding
    }

    /// Unsupported runtimes retain acceptance-order matching.
    private func dequeueTurnID() -> UUID {
        // Legacy callers check hasPendingTurnIDs before dequeuing.
        correlation.takeFirst()!
    }

    /// Drain all remaining IDs and reset.
    private func drainAllTurnIDs() -> [UUID] {
        hookRejectionWitness = nil
        cooperativeInputIDs.removeAll()
        return correlation.drain()
    }

    /// Reset the queue to empty.
    private func clearTurnIDQueue() {
        correlation = ClaudeNativeTurnCorrelation()
        isolatedCompactInput = nil
        compactReceipt = nil
        correlationFailed = false
        turnWasInterrupted = false
        hookRejectionWitness = nil
        cooperativeInputIDs.removeAll()
    }

    private func emit(_ event: Event) {
        #if DEBUG
            if host.isReasoningExtractionEnabled(),
               case let .stream(result) = event,
               result.type == "reasoning"
            {
                let text = result.reasoning ?? result.text ?? ""
                reasoningDebug("yield event=.stream(reasoning) len=\(text.count) continuationPresent=\(eventsContinuation != nil)")
            }
        #endif
        eventsContinuation?.yield(event)
    }
}
