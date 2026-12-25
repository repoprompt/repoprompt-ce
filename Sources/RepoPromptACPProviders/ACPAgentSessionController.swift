import Darwin
import Foundation
import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptProcess

package actor ACPAgentSessionController {
    /// A successful pipe write is not provider acceptance or turn completion. It only proves
    /// that retrying after a lost response could duplicate input. Independent of controller
    /// teardown so the caller can classify an interrupted, dequeued steering batch.
    package final class PromptWriteReceipt: Sendable {
        private enum WriteAdmissionState {
            case pending
            case admitted
            case revoked
        }

        private struct ReceiptState {
            var admission: WriteAdmissionState = .pending
            var writeAttempted = false
            var written = false
            var onWritten: (@Sendable () -> Void)?
        }

        private let state: OSAllocatedUnfairLock<ReceiptState>

        package init(onWritten: (@Sendable () -> Void)? = nil) {
            state = OSAllocatedUnfairLock(initialState: ReceiptState(onWritten: onWritten))
        }

        /// Atomically revokes write admission before the controller crosses the write boundary.
        /// Returns `true` only when no write has been admitted, attempted, or completed; once
        /// revoked, `tryClaimWriteAdmission()` fails closed before sending any bytes.
        package func tryRevokeBeforeWrite() -> Bool {
            state.withLock { current in
                guard current.admission == .pending, !current.writeAttempted, !current.written else {
                    return false
                }
                current.admission = .revoked
                return true
            }
        }

        /// Atomically claims physical write admission for the controller. Once claimed, recovery
        /// cannot reclaim this batch as unwritten.
        package func tryClaimWriteAdmission() -> Bool {
            state.withLock { current in
                guard current.admission == .pending else { return false }
                current.admission = .admitted
                return true
            }
        }

        package var isRevokedBeforeWrite: Bool {
            state.withLock { $0.admission == .revoked }
        }

        package var mayHaveBeenWritten: Bool {
            state.withLock { $0.written || $0.writeAttempted }
        }

        func noteWriteAttempted() {
            state.withLock { $0.writeAttempted = true }
        }

        package var wasWritten: Bool {
            state.withLock { $0.written }
        }

        func noteWritten() {
            let callback = state.withLock { current -> (@Sendable () -> Void)? in
                current.written = true
                let taken = current.onWritten
                current.onWritten = nil
                return taken
            }
            callback?()
        }
    }

    package struct SteeringReplacementToken: Hashable {
        package let predecessorPromptTurnID: UUID
        package let replacementBatchID: UUID

        package init(predecessorPromptTurnID: UUID, replacementBatchID: UUID) {
            self.predecessorPromptTurnID = predecessorPromptTurnID
            self.replacementBatchID = replacementBatchID
        }
    }

    package enum SteeringInterruptDisposition: Equatable {
        case interrupted(SteeringReplacementToken)
        case predecessorCompleted
        case readyWithoutPredecessor
    }

    struct HeldSteeringReplacement {
        let token: SteeringReplacementToken
        var heldTerminal: (state: AgentSessionRunState, errorText: String?)?
    }

    var heldSteeringReplacement: HeldSteeringReplacement?

    package struct RequestTimeouts {
        package let bootstrapSeconds: TimeInterval
        package let operationalSeconds: TimeInterval

        package init(bootstrapSeconds: TimeInterval, operationalSeconds: TimeInterval = 30) {
            self.bootstrapSeconds = bootstrapSeconds
            self.operationalSeconds = operationalSeconds
        }

        package static let `default` = RequestTimeouts(
            bootstrapSeconds: 30,
            operationalSeconds: 30
        )
    }

    package enum DiagnosticEvent {
        case phaseStarted(String)
        case phaseCompleted(String)
        case outboundJSON(String)
        case inboundJSON(String)
        case stderrLine(String)
        case info(String)
        case invalidJSON(String)
        case unmatchedResponse(id: String, line: String)
    }

    package typealias DiagnosticSink = @Sendable (DiagnosticEvent) -> Void

    package enum State: String {
        case idle
        case launching
        case initialized
        case openingSession
        case sessionOpen
        case promptRunning
        case closing
        case closed
        case failed
    }

    /// The slash commands a live ACP session currently advertises through `available_commands_update`.
    ///
    /// Scoped to the provider session that advertised them: each update replaces the whole list, and
    /// the snapshot is dropped when a session starts opening and whenever the controller enters
    /// `.failed`, `.closing`, or `.closed`. Names are stored without a leading `/`.
    package struct AdvertisedCommands: Equatable {
        package let sessionID: String
        package let names: Set<String>

        package init(sessionID: String, names: Set<String>) {
            self.sessionID = sessionID
            self.names = names
        }
    }

    /// Why an advertised provider command was refused before anything was written to the provider.
    package struct ProviderCommandRefusal: LocalizedError, Equatable {
        package let reason: String
        /// False when the refusal is because this controller can no longer run turns (not open, no
        /// process), so its owner should retire it as after any failed turn.
        package let sessionIsUsable: Bool

        package var errorDescription: String? {
            reason
        }
    }

    /// The caller's task was cancelled before an advertised provider command was written.
    package struct ProviderCommandCancelledBeforeSend: Error {}

    package struct BootstrapResult {
        package let sessionID: String
        package let providerSessionIdentity: ACPProviderSessionIdentity
        package let loadSessionSupported: Bool
        package let didFallbackToNewSessionAfterLoadFailure: Bool
        package let invalidatedResumeSessionID: String?
    }

    enum ControllerError: LocalizedError {
        case invalidState(expected: String, actual: State)
        case processNotRunning
        case protocolViolation(String)
        case requestFailed(String, code: Int? = nil)
        case requestTimedOut(method: String, timeoutSeconds: TimeInterval, launchDescription: String?, diagnosticHint: String?)
        case transportClosed

        var errorDescription: String? {
            switch self {
            case let .invalidState(expected, actual):
                return "ACP controller expected \(expected), but was \(actual.rawValue)."
            case .processNotRunning:
                return "ACP process is not running."
            case let .protocolViolation(message):
                return "ACP protocol violation: \(message)"
            case let .requestFailed(message, code):
                if let code {
                    return "ACP request failed: \(message) (code \(code))"
                }
                return "ACP request failed: \(message)"
            case let .requestTimedOut(method, timeoutSeconds, launchDescription, diagnosticHint):
                var message = "ACP request \(method) timed out after \(Self.formattedTimeout(timeoutSeconds))."
                if let launchDescription, !launchDescription.isEmpty {
                    message += " Launched: `\(launchDescription)`."
                }
                if let diagnosticHint, !diagnosticHint.isEmpty {
                    message += " \(diagnosticHint)"
                }
                return message
            case .transportClosed:
                return "ACP transport closed unexpectedly."
            }
        }

        static func formattedTimeout(_ seconds: TimeInterval) -> String {
            if seconds.rounded(.towardZero) == seconds {
                return "\(Int(seconds))s"
            }
            return String(format: "%.1fs", seconds)
        }
    }

    package nonisolated static func isAuthenticationRequired(_ error: any Error) -> Bool {
        // ACP reserves -32000 for authentication-required responses.
        guard case let ControllerError.requestFailed(_, code) = error else { return false }
        return code == -32000
    }

    enum JSONRPCID: Hashable {
        case string(String)
        case int(Int)
        case double(Double)

        var storageKey: String {
            switch self {
            case let .string(value):
                "s:\(value)"
            case let .int(value):
                "i:\(value)"
            case let .double(value):
                "d:\(value)"
            }
        }

        var displayValue: String {
            switch self {
            case let .string(value):
                value
            case let .int(value):
                String(value)
            case let .double(value):
                String(value)
            }
        }

        var jsonValue: Any {
            switch self {
            case let .string(value):
                value
            case let .int(value):
                value
            case let .double(value):
                value
            }
        }
    }

    struct PendingPermissionRequest {
        let rpcID: JSONRPCID
        let options: [PermissionOption]
        let request: AgentApprovalRequest
    }

    struct RequestResponse {
        let result: [String: Any]
        let inboundSequence: UInt64
    }

    struct PendingRequest {
        let method: String
        let continuation: CheckedContinuation<RequestResponse, Error>
        var timeoutTask: Task<Void, Never>?
    }

    struct SessionModeSnapshot {
        let configID: String
        let currentValue: String
        let availableValues: [String]
    }

    struct ParsedSelectConfigOption {
        let id: String
        let currentValue: String
        let choices: [[String: Any]]
    }

    enum ParsedSelectConfigOptionResult {
        case absent
        case valid(ParsedSelectConfigOption)
        case malformed(String)
    }

    enum ParsedModernModeSnapshot {
        case absent
        case valid(SessionModeSnapshot)
        case malformed(String)
    }

    enum ParsedModernModelSnapshot {
        case absent
        case valid(configID: String, models: ACPDiscoveredSessionModels)
        case malformed(String)
    }

    struct BufferedConfigOptionUpdate {
        let sessionID: String
        let update: [String: Any]
        let inboundSequence: UInt64
    }

    struct PromptSettlementWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    struct OpenSessionResult {
        let sessionID: String
        let providerSessionIdentity: ACPProviderSessionIdentity
        let invalidatedResumeSessionID: String?
    }

    struct PermissionOption {
        let optionID: String
        let kind: String
        /// The agent's own wording for this option. Agents that advertise several
        /// distinctly-worded choices are unreadable without it, because the approval
        /// card has no other source for what an option actually means.
        let name: String?
    }

    enum PermissionOptionPreference {
        case optionID(String)
        case kind(String)
    }

    /// Written only from the actor; read synchronously by admission checks that cannot await. The
    /// actor-isolated `promptAdvertisedCommand` re-reads it, together with the live session state,
    /// in the same synchronous step that writes the prompt.
    nonisolated let advertisedCommandsState = OSAllocatedUnfairLock<AdvertisedCommands?>(initialState: nil)

    var eventsContinuation: AsyncStream<NormalizedAgentRuntimeEvent>.Continuation?
    var eventsStream: AsyncStream<NormalizedAgentRuntimeEvent>
    package var events: AsyncStream<NormalizedAgentRuntimeEvent> {
        eventsStream
    }

    package func currentEventsStream() -> AsyncStream<NormalizedAgentRuntimeEvent> {
        eventsStream
    }

    /// Opt-in fencing for private, non-agent Oracle ACP requests. Default-nil for all
    /// Agent Mode and shared headless callers, leaving their behavior unchanged.
    package struct OracleRequestContext {
        package let heartbeat: ProviderTransportHeartbeat?
        package let requiredEnvironment: [String: String]
        package let suppressSensitiveDiagnostics: Bool

        package init(
            heartbeat: ProviderTransportHeartbeat? = nil,
            requiredEnvironment: [String: String] = [:],
            suppressSensitiveDiagnostics: Bool = true
        ) {
            self.heartbeat = heartbeat
            self.requiredEnvironment = requiredEnvironment
            self.suppressSensitiveDiagnostics = suppressSensitiveDiagnostics
        }
    }

    let provider: any ACPAgentProvider
    package nonisolated let providerID: ACPProviderID
    let host: any ACPAgentSessionHost
    let allowsProviderProcessLaunchForTesting: Bool
    let oracleRequestContext: OracleRequestContext?
    let runRequest: ACPRunRequest
    let launchConfiguration: ACPLaunchConfiguration
    let launchedPermissionMode: String?
    let sessionConfiguration: ACPSessionConfiguration
    let mcpClientNameHint: String?
    let logPrefix: String
    let diagnosticSink: DiagnosticSink?
    let requestTimeouts: RequestTimeouts

    /// Modern configOptions are the only configuration authority. Mutations are serialized,
    /// and complete snapshots apply in inbound wire order.
    let configurationMutationMutex = AsyncMutex()
    #if DEBUG
        var debugShouldSuspendNextConfigurationMutationPostcheck = false
        var debugConfigurationMutationPostcheckIsSuspended = false
        var debugConfigurationMutationPostcheckResumeWaiters: [CheckedContinuation<Void, Never>] = []
    #endif

    var state: State = .idle {
        didSet {
            _ = admitUnlessRetiring()
            // A controller that can no longer run turns advertises nothing, whichever path retired it
            // (prompt or protocol failure, process exit, shutdown).
            switch state {
            case .failed, .closing, .closed:
                clearAdvertisedCommands()
                resetAntigravityToolInventory()
            case .idle, .launching, .initialized, .openingSession, .sessionOpen, .promptRunning:
                break
            }
        }
    }

    /// The app rechecks its writer and detaches synchronously on MainActor. Until that
    /// commit, new provider work wins and invalidates the idle observation. After it,
    /// no work may enter while the detached controller is waiting for shutdown.
    package final class IdleRetirementClaim: Sendable {
        private enum State { case pending, invalidated, committed }
        private let state = OSAllocatedUnfairLock(initialState: State.pending)

        package func commit() -> Bool {
            state.withLock {
                guard $0 == .pending else { return false }
                $0 = .committed
                return true
            }
        }

        fileprivate func invalidate() -> Bool {
            state.withLock {
                guard $0 != .committed else { return false }
                $0 = .invalidated
                return true
            }
        }
    }

    private var idleRetirement: IdleRetirementClaim?

    func admitUnlessRetiring() -> Bool {
        guard let idleRetirement else { return true }
        guard idleRetirement.invalidate() else { return false }
        self.idleRetirement = nil
        return true
    }

    package func claimIdleRetirement() -> IdleRetirementClaim? {
        guard !hasExecutionInFlight, heldSteeringReplacement == nil, supersededPromptTurnID == nil,
              pendingPermissionRequests.isEmpty, antigravityOpenToolIDs.isEmpty,
              !antigravityToolInventoryUncertain, admitUnlessRetiring() else { return nil }
        let claim = IdleRetirementClaim()
        idleRetirement = claim
        return claim
    }

    package enum ToolInventory: Equatable {
        case empty, open, uncertain
    }

    /// ACP updates lack a turn ID. Keep observed open-tool activity across prompt boundaries so
    /// reconnect cannot retire a controller while a spanning native tool call is still open.
    /// Tool IDs are opaque. Canonically equivalent Unicode spellings can name different calls.
    var antigravityOpenToolIDs: Set<Data> = []
    var antigravityToolInventoryUncertain = false

    /// Native tools run inside this controller's process, so none is open before its first prompt
    /// or after it can no longer run turns.
    func resetAntigravityToolInventory() {
        antigravityOpenToolIDs.removeAll()
        antigravityToolInventoryUncertain = false
    }

    package var antigravityToolInventory: ToolInventory {
        antigravityToolInventoryUncertain ? .uncertain : antigravityOpenToolIDs.isEmpty ? .empty : .open
    }

    /// Provider-owned execution readiness, independent of the app's published run state.
    package var hasExecutionInFlight: Bool {
        if processRetirementTask != nil, state != .closing { return false }
        if activePromptTurnID != nil { return true }
        switch state {
        case .launching, .initialized, .openingSession, .promptRunning, .closing:
            return true
        case .idle, .sessionOpen, .failed, .closed:
            return false
        }
    }

    var process: SpawnedProcess?
    var stdoutChannel: FileHandleChunkChannel?
    var stderrChannel: FileHandleChunkChannel?
    var stdoutConsumerTask: Task<Void, Never>?
    var stderrConsumerTask: Task<Void, Never>?
    var processExitObserver: ChildProcessExitObserver?
    var processRetirementTask: Task<Void, Never>?
    var shutdownTask: Task<Void, Never>?
    var stdoutFramer = LineFramer()
    var stderrFramer = LineFramer()
    var launchDescription: String?
    var stdoutByteCount = 0
    var stdoutLineCount = 0
    var invalidACPLineCount = 0
    var stderrLineCount = 0
    var lastStdoutPreview: String?
    var lastInvalidACPLinePreview: String?
    var lastStderrPreview: String?
    var nextRequestID = 1
    var inboundMessageSequence: UInt64 = 0
    var pendingRequests: [String: PendingRequest] = [:]
    var openCodeLimitGrace: Duration?
    var lastOpenCodePromptProgress: Date?
    var retiredOpenCodePromptKey: String?
    // Wire identity is typed; approval identity is a fresh incarnation owned by this controller.
    var pendingPermissionRequests: [String: PendingPermissionRequest] = [:]
    var permissionStorageKeyByApprovalID: [String: String] = [:]
    var recentDevinToolCalls: [String: [String: Any]] = [:]
    var recentDevinToolCallIDs: [String] = []
    var activePromptTurnID: UUID?
    var antigravityHeadlessTools: AntigravityHeadlessToolPolicy?
    var activePromptRequestKey: String?
    var supersededPromptTurnID: UUID?
    var supersededPromptRequestKey: String?
    var retiredPromptRequestKeys: Set<String> = []
    var activePromptOpenCodeStderrError: String?
    #if DEBUG
        var activePromptSessionUpdateCounts: [String: Int] = [:]
        var activePromptNormalizedStreamCount = 0
    #endif
    var activePromptNormalizedContentCount = 0
    var activePromptNormalizedReasoningCount = 0
    var promptSettlementWaitersByTurnID: [UUID: [PromptSettlementWaiter]] = [:]
    var sessionID: String?
    var providerSessionIdentity: ACPProviderSessionIdentity
    var didEmitTerminal = false
    var lastPromptFailurePreservedSession = false
    var eventStreamFinished = false
    var loadSessionSupported = false
    var promptImagesSupported = false
    var discoveredSessionModels: ACPDiscoveredSessionModels?
    var sessionModelConfigOptionID: String?
    /// True when the provider conforms to `ACPDirectSessionModelProvider` and the session
    /// advertised no modern `configOptions` model selector, so model application flows
    /// through the provider-owned direct RPC (e.g. Grok's `session/set_model`).
    var antigravityAdvertisedModels: [AgentModelOption] = []
    var sessionModelDirectSelectionSupported = false
    /// True only when `discoveredSessionModels` was parsed from THIS session's live
    /// session/new|load response. Post-mutation state updates never promote warmed
    /// registry data to live authority — effort-bearing selections require this.
    var sessionModelSnapshotHasLiveAuthority = false
    var sessionModelFailureReason: String?
    var sessionModeSnapshot: SessionModeSnapshot?
    var sessionModeFailureReason: String?
    var lastAppliedConfigurationSequence: UInt64 = 0
    var bufferedConfigOptionUpdates: [BufferedConfigOptionUpdate] = []
    var suppressSessionLoadReplayUpdates = false
    var fallbackResumeSessionIDForPromptClearing: String?
    var autoApproveAllToolPermissions: Bool
    let antigravityFullAccessAuthority = OSAllocatedUnfairLock<(@Sendable () -> Bool)?>(initialState: nil)
    var antigravityPermissionChange: (id: UUID, modeID: String, yoloMayBeActive: Bool)?
    var configuredAntigravityPermissionModeID: String?
    var expectedMCPRunID: UUID?
    var registeredExpectedAgentPID: pid_t?
    var expectedPIDRegistration: Task<Void, Never>?
    #if DEBUG
        let rawACPCaptureURL: URL?
    #endif

    package func currentDiscoveredSessionModels() -> ACPDiscoveredSessionModels? {
        discoveredSessionModels
    }

    package func cursorAvailableModelCatalog() async throws -> ACPDiscoveredSessionModels {
        guard provider.providerID == .cursor else {
            throw ControllerError.requestFailed("Cursor model catalog is only available for Cursor ACP sessions.")
        }
        guard state == .sessionOpen || state == .promptRunning else {
            throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
        }
        let response = try await sendRequest(method: "cursor/list_available_models", params: [:])
        guard let rawModels = response["models"] as? [[String: Any]] else {
            throw ControllerError.protocolViolation("cursor/list_available_models response missing models")
        }

        var options: [AgentModelOption] = []
        var parameterSets: [ACPModelParameterSet] = []
        for rawModel in rawModels {
            guard let option = parseDiscoveredConfigModelOption(from: rawModel) else { continue }
            options.append(option)
            guard let configOptions = rawModel["configOptions"] as? [[String: Any]] else { continue }
            parameterSets.append(contentsOf: parseModelParameterSets(
                from: configOptions,
                baseModelRaw: option.rawValue
            ))
        }
        let mergedOptions = mergeModelOptions(options)
        guard !mergedOptions.isEmpty else {
            throw ControllerError.protocolViolation("cursor/list_available_models response has no usable models")
        }
        return ACPDiscoveredSessionModels(
            options: mergedOptions,
            currentModelRaw: discoveredSessionModels?.currentModelRaw,
            modelParameterSets: parameterSets
        )
    }

    package init(
        provider: any ACPAgentProvider,
        runRequest: ACPRunRequest,
        host: any ACPAgentSessionHost,
        diagnosticSink: DiagnosticSink? = nil,
        requestTimeouts: RequestTimeouts = .default,
        allowsProviderProcessLaunchForTesting: Bool = false,
        oracleRequestContext: OracleRequestContext? = nil
    ) throws {
        antigravityHeadlessTools = (provider as? AntigravityACPAgentProvider)?.headlessToolPolicy
        self.provider = provider
        providerID = provider.providerID
        self.host = host
        self.allowsProviderProcessLaunchForTesting = allowsProviderProcessLaunchForTesting
        self.oracleRequestContext = oracleRequestContext
        providerSessionIdentity = ACPProviderSessionIdentity(
            providerID: provider.providerID,
            loadSessionID: runRequest.resumeSessionID,
            loadSessionIDConfidence: runRequest.resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? .candidate : .unavailable
        )
        self.runRequest = runRequest
        let sessionConfiguration = try provider.makeSessionConfiguration(
            for: runRequest,
            mcpServer: host.repoPromptMCPConfiguration
        )
        try host.preflightInjectedMCPServers(in: sessionConfiguration)
        self.sessionConfiguration = sessionConfiguration
        launchConfiguration = try provider.makeLaunchConfiguration(for: runRequest)
        launchedPermissionMode = provider.providerID == .devin
            ? host.normalizedDevinPermissionMode(runRequest.launchPermissionMode)
            : runRequest.launchPermissionMode
        autoApproveAllToolPermissions = runRequest.autoApproveAllToolPermissions
        mcpClientNameHint = host.mcpClientNameHint(for: runRequest.agentKind)
        logPrefix = "[ACP][\(provider.providerID.rawValue)]"
        self.diagnosticSink = diagnosticSink
        self.requestTimeouts = requestTimeouts
        #if DEBUG
            rawACPCaptureURL = (oracleRequestContext?.suppressSensitiveDiagnostics == true)
                ? nil
                : Self.resolveRawACPCaptureURL(for: provider.providerID)
        #endif

        let stream = Self.makeEventsStream()
        eventsStream = stream.stream
        eventsContinuation = stream.continuation
        #if DEBUG
            Self.captureLaunchConfigurationIfEnabled(
                rawACPCaptureURL: rawACPCaptureURL,
                providerID: provider.providerID,
                launchConfiguration: launchConfiguration
            )
        #endif
    }

    deinit {
        eventsContinuation?.finish()
        // A running retirement or shutdown task keeps the controller alive until
        // cleanup is complete. Otherwise the last owner may have dropped a live
        // session without a shutdown call. Transfer only this launch's resources.
        guard shutdownTask == nil, processRetirementTask == nil else { return }
        stdoutChannel?.close()
        stderrChannel?.close()
        process?.stdin?.closeFile()
        let group = process?.processGroupID
        let heartbeat = oracleRequestContext?.heartbeat
        let observer = processExitObserver
        let pid = registeredExpectedAgentPID
        let name = mcpClientNameHint
        let runID = expectedMCPRunID
        Task { [host, provider, launchConfiguration] in
            await heartbeat?.stop()
            if let observer {
                await ProcessTermination.terminateObservedProcessFamily(observer: observer, processGroupID: group)
            }
            if let pid, let name {
                await host.clearExpectedAgentPID(pid, clientName: name, runID: runID)
            }
            await provider.cleanupLaunchArtifacts(for: launchConfiguration)
            await host.finishControllerResources()
        }
    }

    package var hasReusableSession: Bool {
        state == .sessionOpen && process != nil && sessionID != nil
    }

    /// Whether the latest prompt turn failed with an error the provider attests left its session
    /// open, and the session is still reusable now.
    package var retainsSessionAfterLastPromptFailure: Bool {
        lastPromptFailurePreservedSession && hasReusableSession
    }

    /// Whether a provider session is live right now — open or running a turn — as opposed to
    /// starting up, closed, or never begun. Busy still counts as live; turn admission is a
    /// separate question from whether the session exists at all.
    package var hasLiveProviderSession: Bool {
        (state == .sessionOpen || state == .promptRunning) && process != nil && sessionID != nil
    }

    /// Whether this controller can never run another turn (failed, closing, closed, or without a
    /// process), as opposed to being merely busy with one.
    package var isRetired: Bool {
        switch state {
        case .failed, .closing, .closed:
            true
        case .idle, .launching, .initialized, .openingSession, .sessionOpen, .promptRunning:
            process == nil
        }
    }

    package func isCompatibleWith(request: ACPRunRequest, forActiveSteering: Bool = false) -> Bool {
        guard let providerID = request.agentKind.acpProviderID,
              provider.providerID == providerID,
              normalizedWorkspacePath(runRequest.workspacePath) == normalizedWorkspacePath(request.workspacePath)
        else {
            return false
        }
        // A provider-native launch-time permission flag (Devin `--permission-mode`) is baked
        // into the running process's argv; compare its normalized launched value so later
        // request-carrier changes cannot drift the reuse key from the process.
        if provider.providerID == .devin {
            guard host.recognizedDevinPermissionMode(request.launchPermissionMode) else {
                return false
            }
        }
        let requestedPermissionMode = provider.providerID == .devin
            ? host.normalizedDevinPermissionMode(request.launchPermissionMode)
            : request.launchPermissionMode
        guard launchedPermissionMode == requestedPermissionMode else {
            return false
        }
        if provider.providerID == .antigravity {
            if forActiveSteering {
                return hasConfiguredAntigravityPermissionMode(request.sessionModeID, yolo: request.autoApproveAllToolPermissions)
            }
            return runRequest.autoApproveAllToolPermissions == request.autoApproveAllToolPermissions
        }
        if provider.providerID == .grokBuild {
            // Grok full access is a launch flag and "default" sends no model RPC, so a live
            // process can never move between permission profiles or back to the provider
            // default: those transitions must build a fresh controller.
            guard runRequest.autoApproveAllToolPermissions == request.autoApproveAllToolPermissions else {
                return false
            }
            guard normalizedModelString(runRequest.modelString) == normalizedModelString(request.modelString) else {
                return false
            }
            return true
        }
        // Selection changes are already blocked/managed by the agent-mode UI while
        // a run is active. For live steering, controller identity + provider +
        // workspace are the safety boundary; model aliases/defaults/discovered
        // current-model values should not prevent session/cancel from being sent.
        return true
    }

    package func normalizeError(_ error: Error) -> Error {
        provider.normalizeError(error)
    }

    package func setExpectedMCPRunID(_ runID: UUID?) {
        expectedMCPRunID = runID
    }

    package func activeExpectedAgentPIDRegistration() -> (runID: UUID, pid: pid_t)? {
        guard shutdownTask == nil, state != .closing, state != .closed, state != .failed,
              let runID = expectedMCPRunID, let pid = registeredExpectedAgentPID,
              process?.pid == pid else { return nil }
        return (runID, pid)
    }

    /// The app may attach routing resources only to this still-live original process host.
    /// This is not session command admission or evidence of shutdown completion.
    package func hostForRoutingHandoff(expectedRunID: UUID) -> (any ACPAgentSessionHost)? {
        guard expectedMCPRunID == expectedRunID, shutdownTask == nil, processRetirementTask == nil,
              state != .closing, state != .closed
        else { return nil }
        return host
    }

    package func checkAntigravityHeadlessToolUsage() throws {
        if let violation = antigravityHeadlessTools?.violation {
            throw AIProviderError.invalidConfiguration(detail: violation)
        }
    }

    var antigravityLaunchedWithYolo: Bool {
        provider.providerID == .antigravity && launchConfiguration.arguments.contains(AntigravityACPAgentProvider.yoloLaunchArgument)
    }

    package nonisolated func updateAntigravityFullAccessAuthority(
        _ permitsFullAccess: @escaping @Sendable () -> Bool, allowPrivilegeIncrease: Bool = true
    ) {
        antigravityFullAccessAuthority.withLock { authority in
            if allowPrivilegeIncrease || authority?() == true {
                authority = permitsFullAccess
            } else {
                authority = { false }
            }
        }
    }

    var antigravityFullAccessIsCurrent: Bool {
        antigravityFullAccessAuthority.withLock { $0?() ?? true }
    }

    var antigravityPromptRequiresFullAccess: Bool {
        antigravityLaunchedWithYolo
            || autoApproveAllToolPermissions
            || configuredAntigravityPermissionModeID == "yolo"
            || sessionModeSnapshot?.currentValue.caseInsensitiveCompare("yolo") == .orderedSame
            || antigravityPermissionChange?.yoloMayBeActive == true
    }

    package func hasConfiguredAntigravityPermissionMode(_ modeID: String?, yolo: Bool) -> Bool {
        hasLiveProviderSession && antigravityPermissionChange == nil
            && configuredAntigravityPermissionModeID == modeID
            && autoApproveAllToolPermissions == yolo
            && (yolo ? antigravityFullAccessIsCurrent : !antigravityLaunchedWithYolo)
    }

    package func applyAntigravityPermissionMode(
        _ modeID: String,
        yolo: Bool,
        allowPrivilegeIncrease: Bool = true,
        isCurrent: (@Sendable () async -> Bool)? = nil
    ) async throws {
        guard provider.providerID == .antigravity, await isCurrent?() != false,
              !yolo || antigravityFullAccessIsCurrent,
              state != .closing, state != .closed, state != .failed else { return }
        try Task.checkCancellation()
        let previousMode = configuredAntigravityPermissionModeID ?? runRequest.sessionModeID
        if !allowPrivilegeIncrease {
            if yolo, !autoApproveAllToolPermissions { return }
            if modeID == "auto_edit", previousMode != "auto_edit", previousMode != "yolo",
               !autoApproveAllToolPermissions, !antigravityLaunchedWithYolo { return }
        }
        // Startup and the live observer may both apply the same current mode as ACP opens.
        let changeID = if let pending = antigravityPermissionChange, pending.modeID == modeID,
                          autoApproveAllToolPermissions == yolo
        {
            pending.id
        } else {
            UUID()
        }
        // A superseded upgrade can still reach the provider before the next mode is verified.
        let yoloMayBeActive = yolo || antigravityPermissionChange?.yoloMayBeActive == true
        antigravityPermissionChange = (changeID, modeID, yoloMayBeActive)
        setAutoApproveAllToolPermissions(yolo, resolvingPending: yolo)
        if !yolo, antigravityLaunchedWithYolo {
            // A mode RPC cannot remove an approval bypass baked into the process argv.
            await shutdown()
            return
        }
        // Before the session opens, the runner will apply the latest complete permission mode.
        guard hasLiveProviderSession else { return }
        do {
            try await configurationMutationMutex.withLock { [weak self] in
                guard let self else { throw CancellationError() }
                try await applyAntigravityPermissionModeSerialized(modeID, yolo: yolo, changeID: changeID, isCurrent: isCurrent)
            }
        } catch {
            guard await isCurrent?() != false, antigravityPermissionChange?.id == changeID else { return }
            // An unconfirmed restrictive mode may leave the previous native permissions active.
            if !yolo { await shutdown() }
            throw error
        }
    }

    func applyAntigravityPermissionModeSerialized(
        _ modeID: String, yolo: Bool, changeID: UUID, isCurrent: (@Sendable () async -> Bool)?
    ) async throws {
        guard await isCurrent?() != false, antigravityPermissionChange?.id == changeID,
              !yolo || antigravityFullAccessIsCurrent else { return }
        try Task.checkCancellation()
        if modeID == "default", sessionModeSnapshot == nil,
           let configuredAntigravityPermissionModeID, configuredAntigravityPermissionModeID != "default"
        {
            throw ControllerError.requestFailed("Antigravity no longer advertises the permission mode selector.")
        }
        do {
            try await setSessionModeSerialized(modeID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard yolo, hasLiveProviderSession else { throw error }
            // Explicit Full Access can still answer one-time permission requests without a native mode selector.
            log("Antigravity native Yolo unavailable; using per-request Full Access: \(error.localizedDescription)")
        }
        guard await isCurrent?() != false, antigravityPermissionChange?.id == changeID else { return }
        configuredAntigravityPermissionModeID = modeID
        antigravityPermissionChange = nil
    }

    package func setAutoApproveAllToolPermissions(_ enabled: Bool, resolvingPending: Bool = false) {
        autoApproveAllToolPermissions = enabled
        guard enabled, resolvingPending else { return }
        for pending in Array(pendingPermissionRequests.values) {
            if respondToPendingPermissionRequestForFullAccess(id: pending.request.requestID.displayValue) {
                emit(.approvalCancelled(pending.request.requestID))
            }
        }
    }

    #if DEBUG
        var testRejectNextTurnPreparation = false
        var testHoldNextSteeringInterrupt = false
        var testSteeringInterruptEntered = false
        var testSteeringInterruptEntryWaiter: CheckedContinuation<Void, Never>?
        var testSteeringInterruptGate: CheckedContinuation<Void, Never>?

        package func test_replayNotifications(
            _ packets: [(String, [String: Any])], sessionID: String, loadReplay: Bool, activePrompt: Bool = true
        ) async -> [NormalizedAgentRuntimeEvent] {
            self.sessionID = sessionID
            suppressSessionLoadReplayUpdates = loadReplay
            activePromptTurnID = activePrompt ? UUID() : nil
            for (method, params) in packets {
                handleNotification(method: method, params: params, inboundSequence: 1)
            }
            finishEventsIfNeeded()
            var results: [NormalizedAgentRuntimeEvent] = []
            for await event in eventsStream {
                results.append(event)
            }
            return results
        }

        package func test_rejectNextTurnPreparation() {
            testRejectNextTurnPreparation = true
        }

        package func test_holdNextSteeringInterrupt() {
            testHoldNextSteeringInterrupt = true
            testSteeringInterruptEntered = false
        }

        package func test_waitForSteeringInterruptEntry() async {
            if testSteeringInterruptEntered { return }
            await withCheckedContinuation { testSteeringInterruptEntryWaiter = $0 }
        }

        package func test_releaseSteeringInterrupt() {
            testSteeringInterruptGate?.resume()
            testSteeringInterruptGate = nil
        }
    #endif

    @discardableResult
    package func prepareForNextTurn() -> Bool {
        #if DEBUG
            if testRejectNextTurnPreparation {
                testRejectNextTurnPreparation = false
                return false
            }
        #endif
        guard state == .sessionOpen, process != nil, sessionID != nil, admitUnlessRetiring() else { return false }
        heldSteeringReplacement = nil
        didEmitTerminal = false
        lastPromptFailurePreservedSession = false
        eventStreamFinished = false
        resetEventsStreamForNextTurn()
        return true
    }

    func enableOpenCodeHeadlessPromptLimitHandling(grace: Duration) {
        guard provider.providerID == .openCode, state == .idle else { return }
        openCodeLimitGrace = grace
    }

    package func bootstrap(permitsLaunch: (@Sendable () async -> Bool)? = nil) async throws -> BootstrapResult {
        guard state == .idle, admitUnlessRetiring() else {
            throw ControllerError.invalidState(expected: "idle", actual: state)
        }
        try ProviderProcessLaunchPolicy.check(allowsLaunchInTests: allowsProviderProcessLaunchForTesting)
        promptImagesSupported = false
        state = .launching
        log("Launching ACP transport")
        diagnose(.phaseStarted("launch"))
        var environment = await resolvedEnvironment()
        guard state == .launching else { throw CancellationError() }
        if let oracleRequestContext {
            guard !Task.isCancelled else {
                state = .failed
                throw CancellationError()
            }
            for (key, expectedValue) in oracleRequestContext.requiredEnvironment.sorted(by: { $0.key < $1.key })
                where environment[key] != expectedValue
            {
                state = .failed
                throw AIProviderError.invalidConfiguration(
                    detail: "ACP child environment did not preserve required variable \(key)."
                )
            }
        }
        if openCodeLimitGrace != nil {
            // OpenCode v1 only writes its structured halt diagnostic to stderr with this opt-in.
            environment["OPENCODE_PRINT_LOGS"] = "1"
            environment["OPENCODE_LOG_LEVEL"] = "ERROR"
        }
        try host.preflightInjectedMCPServers(in: sessionConfiguration, environment: environment)
        let workingDirectory = CommandPathResolver.expandPath(
            launchConfiguration.workingDirectory ?? FileManager.default.temporaryDirectory.path,
            environment: environment
        )
        let resolvedCommand = CommandPathResolver.resolve(
            launchConfiguration.command,
            environment: environment,
            additionalPaths: launchConfiguration.additionalPathHints,
            preferredBasenames: [launchConfiguration.command]
        )
        do {
            if let expectedExecutableIdentity = launchConfiguration.expectedExecutableIdentity {
                try expectedExecutableIdentity.validateForTrustedPathLaunch(atPath: resolvedCommand)
            }
        } catch {
            await recordRunLaunchContract(
                event: "acp_launch_validation_failed",
                resolvedCommand: resolvedCommand,
                workingDirectory: workingDirectory,
                pid: nil,
                error: error
            )
            throw error
        }
        launchDescription = Self.displayCommand(
            command: resolvedCommand,
            arguments: Self.redactedLaunchArguments(launchConfiguration.arguments)
        )
        logLaunchContract(command: resolvedCommand, workingDirectory: workingDirectory)
        diagnose(.info("Launching ACP command: \(launchDescription ?? resolvedCommand)"))
        if let permitsLaunch, await !permitsLaunch() { throw CancellationError() }
        guard state == .launching, !Task.isCancelled,
              !antigravityLaunchedWithYolo || antigravityFullAccessIsCurrent else { throw CancellationError() }
        let spawned: SpawnedProcess
        do {
            spawned = try ProcessLauncher.spawn(
                command: resolvedCommand,
                arguments: launchConfiguration.arguments,
                environment: environment,
                workingDirectory: workingDirectory,
                purpose: .provider,
                allowsProviderProcessLaunchForTesting: allowsProviderProcessLaunchForTesting
            )
        } catch {
            await recordRunLaunchContract(
                event: "acp_launch_spawn_failed",
                resolvedCommand: resolvedCommand,
                workingDirectory: workingDirectory,
                pid: nil,
                error: error
            )
            throw error
        }
        process = spawned
        let observer = ChildProcessExitObserver.observe(pid: spawned.pid)
        processExitObserver = observer
        do {
            try startReaders(stdout: spawned.stdout, stderr: spawned.stderr)
        } catch {
            // Both descriptors are validated before either reader takes ownership.
            try? spawned.stdout.close()
            try? spawned.stderr.close()
            state = .failed
            await retireProcess().value
            throw ControllerError.protocolViolation("Failed to start ACP process readers: \(error.localizedDescription)")
        }
        defer {
            if state != .sessionOpen, state != .closing, state != .closed {
                // Keep the failed bootstrap phase for diagnostic callers. Resource
                // retirement independently prevents any later prompt admission.
                retireProcess()
            }
        }
        await registerExpectedAgentPIDIfNeeded(spawned.pid)
        guard state == .launching, process != nil else {
            if oracleRequestContext != nil {
                if state != .closing, state != .closed {
                    state = .failed
                }
                throw CancellationError()
            }
            throw ControllerError.transportClosed
        }
        startProcessWaitTask(for: observer)
        oracleRequestContext?.heartbeat?.start()
        await recordRunLaunchContract(
            event: "acp_launch_contract_resolved",
            resolvedCommand: resolvedCommand,
            workingDirectory: workingDirectory,
            pid: nil,
            error: nil
        )
        await recordRunLaunchContract(
            event: "acp_process_spawned",
            resolvedCommand: resolvedCommand,
            workingDirectory: workingDirectory,
            pid: spawned.pid,
            error: nil
        )
        guard state == .launching else { throw ControllerError.transportClosed }
        diagnose(.phaseCompleted("launch"))

        log("ACP initialize")
        diagnose(.phaseStarted("initialize"))
        var clientCapabilities: [String: Any] = [
            "fs": [
                "readTextFile": false,
                "writeTextFile": false
            ],
            "terminal": false
        ]
        if provider.supportsParameterizedModelPicker {
            clientCapabilities["_meta"] = ["parameterizedModelPicker": true]
        }
        let initializeResponse = try await sendRequest(
            method: "initialize",
            params: [
                "protocolVersion": 1,
                "clientInfo": [
                    "name": "RepoPrompt",
                    "version": host.applicationVersion
                ],
                "clientCapabilities": clientCapabilities
            ]
        )
        guard state == .launching else { throw ControllerError.transportClosed }
        diagnose(.phaseCompleted("initialize"))
        state = .initialized

        let authMethods = initializeResponse["authMethods"] as? [[String: Any]] ?? []
        let authContext = ACPAuthenticationContext(
            authMethodIDs: Self.authMethodIDs(from: authMethods),
            environment: environment
        )
        if let authMethodID = provider.preferredAuthMethodID(context: authContext) {
            log("ACP authenticate via \(authMethodID)")
            diagnose(.phaseStarted("authenticate"))
            _ = try await sendRequest(
                method: "authenticate",
                params: ["methodId": authMethodID]
            )
            diagnose(.phaseCompleted("authenticate"))
        }

        guard state == .initialized else { throw ControllerError.transportClosed }
        let capabilities = initializeResponse["agentCapabilities"] as? [String: Any] ?? [:]
        loadSessionSupported = capabilities["loadSession"] as? Bool ?? false
        let promptCapabilities = capabilities["promptCapabilities"] as? [String: Any]
        let imageCapability = promptCapabilities?["image"] as? NSNumber
        promptImagesSupported = imageCapability.map {
            CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue
        } ?? false

        state = .openingSession
        log("Opening ACP session")
        logSessionMCPInjection()
        let openSessionResult = try await openSession()
        guard state == .openingSession else { throw ControllerError.transportClosed }
        if let notification = sessionConfiguration.postOpenNotification {
            try sendJSONLine([
                "jsonrpc": "2.0",
                "method": notification.method,
                "params": notification.params.mapValues { $0.toAny() }
            ])
        }
        sessionID = openSessionResult.sessionID
        state = .sessionOpen

        return BootstrapResult(
            sessionID: openSessionResult.sessionID,
            providerSessionIdentity: openSessionResult.providerSessionIdentity,
            loadSessionSupported: loadSessionSupported,
            didFallbackToNewSessionAfterLoadFailure: fallbackResumeSessionIDForPromptClearing != nil,
            invalidatedResumeSessionID: openSessionResult.invalidatedResumeSessionID
        )
    }

    package func currentProviderSessionIdentity() -> ACPProviderSessionIdentity {
        providerSessionIdentity
    }

    package func refreshProviderSessionIdentityAfterPromptInterruption() async -> ACPProviderSessionIdentity {
        providerSessionIdentity
    }

    /// Whether the live provider session `sessionID` currently advertises the slash command `name`
    /// (given without its leading `/`). A snapshot from any other session never answers. Matching is
    /// deliberately exact and case-sensitive: a differently spelled command is not the one admitted.
    package nonisolated func advertisesCommand(_ name: String, inProviderSession sessionID: String) -> Bool {
        advertisedCommandsState.withLock { snapshot in
            guard let snapshot, snapshot.sessionID == sessionID else { return false }
            return snapshot.names.contains(name)
        }
    }

    package nonisolated func currentAdvertisedCommands() -> AdvertisedCommands? {
        advertisedCommandsState.withLock { $0 }
    }

    package struct PromptTextBudgetExceeded: Error {}

    package enum SupersededPromptFailure: Error {
        /// The previous prompt was written, and ACP replied to the overlapping successor.
        case acknowledgedSuccessor
        case unsettled(underlying: Error?)
    }

    package nonisolated var steersWithoutCancellingPrompt: Bool {
        provider.providerID == .antigravity
    }

    package func prompt(
        _ message: AgentMessage,
        request overrideRunRequest: ACPRunRequest? = nil,
        writeReceipt: PromptWriteReceipt? = nil,
        maximumTextBytes: Int? = nil,
        steeringActivePrompt: Bool = false,
        replacementToken: SteeringReplacementToken? = nil,
        acknowledgeBeforeTerminal: (@Sendable () async -> Void)? = nil
    ) async throws {
        if steeringActivePrompt {
            try Task.checkCancellation()
            guard steersWithoutCancellingPrompt, state == .promptRunning,
                  activePromptTurnID != nil, activePromptRequestKey != nil,
                  supersededPromptTurnID == nil,
                  retiredPromptRequestKeys.count < 64
            else {
                throw ControllerError.invalidState(expected: "active Antigravity prompt", actual: state)
            }
        }
        guard state == .sessionOpen || state == .promptRunning, let sessionID else {
            if let replacementToken {
                abandonSteeringReplacement(token: replacementToken)
            }
            throw ControllerError.invalidState(expected: "sessionOpen or promptRunning", actual: state)
        }
        if !steeringActivePrompt, state == .promptRunning, activePromptTurnID != nil {
            if let replacementToken {
                abandonSteeringReplacement(token: replacementToken)
            }
            throw ControllerError.invalidState(expected: "no active prompt turn", actual: state)
        }
        try await submitPromptTurn(
            .message(message), sessionID: sessionID, overrideRunRequest: overrideRunRequest,
            writeReceipt: writeReceipt, maximumTextBytes: maximumTextBytes,
            steeringActivePrompt: steeringActivePrompt, replacementToken: replacementToken,
            acknowledgeBeforeTerminal: acknowledgeBeforeTerminal
        )
    }

    /// Sends exactly `/<name>` to the idle session that still advertises it. The run's current
    /// request must remain compatible with the live process, including its launch-time permission
    /// mode. All checks and the prompt write run on this actor without an intervening suspension;
    /// refusal writes nothing and retains a usable controller. No provider framing or model RPC.
    package func promptAdvertisedCommand(
        _ name: String,
        expectedSessionID: String,
        request overrideRunRequest: ACPRunRequest? = nil
    ) async throws {
        guard !Task.isCancelled else { throw ProviderCommandCancelledBeforeSend() }
        guard state == .sessionOpen || state == .promptRunning, process != nil, let sessionID else {
            throw ProviderCommandRefusal(reason: "The provider session is no longer open.", sessionIsUsable: false)
        }
        guard state == .sessionOpen, activePromptTurnID == nil else {
            throw ProviderCommandRefusal(reason: "The provider session is running a turn.", sessionIsUsable: true)
        }
        guard sessionID == expectedSessionID else {
            throw ProviderCommandRefusal(reason: "The provider session changed.", sessionIsUsable: true)
        }
        guard advertisesCommand(name, inProviderSession: sessionID) else {
            throw ProviderCommandRefusal(
                reason: "The provider session no longer advertises /\(name).",
                sessionIsUsable: true
            )
        }
        guard isCompatibleWith(request: effectivePromptRunRequest(override: overrideRunRequest)) else {
            throw ProviderCommandRefusal(
                reason: "The current request is incompatible with the live provider process.",
                sessionIsUsable: true
            )
        }
        try await submitPromptTurn(
            .providerCommand("/\(name)"),
            sessionID: sessionID,
            overrideRunRequest: overrideRunRequest
        )
    }

    package nonisolated static func promptTextExceedsBudget(_ blocks: [[String: Any]], maximumBytes: Int) -> Bool {
        let text = blocks.compactMap { $0["text"] as? String }
        // Include the separator between any additional text blocks (for example image titles).
        return text.reduce(max(0, text.count - 1) * "\n\n".utf8.count) { $0 + $1.utf8.count } > maximumBytes
    }
}
