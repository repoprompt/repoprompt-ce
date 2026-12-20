//
//  InteractiveMCPClientSession.swift
//  repoprompt-mcp
//
//  Manages the MCP client connection for interactive CLI mode.
//  Handles bootstrap handshake, tool caching, and tool calls.
//

import Foundation
import Logging
import MCP
import RepoPromptDomainRuntime
import RepoPromptShared

// MARK: - Progress Notification (CLI-side)

/// MCP notification wrapper for progress updates.
/// Uses RepoPromptProgressParams from shared MCPControlMessages.
struct CLIProgressNotification: MCP.Notification {
    typealias Parameters = RepoPromptProgressParams
    static let name: String = "repoprompt/control/progress"
}

private struct BindContextWorkspace: Decodable {
    let id: UUID
    let name: String
}

private struct BindContextTab: Decodable {
    let contextID: UUID
    let name: String

    private enum CodingKeys: String, CodingKey {
        case contextID = "context_id"
        case name
    }
}

private struct BindContextWindow: Decodable {
    let windowID: Int
    let workspace: BindContextWorkspace?
    let tabs: [BindContextTab]

    private enum CodingKeys: String, CodingKey {
        case windowID = "window_id"
        case workspace
        case tabs
    }
}

struct BindContextBinding: Decodable {
    let bindingKind: String
    let windowID: Int?
    let contextID: UUID?
    let workspaceName: String?

    private enum CodingKeys: String, CodingKey {
        case bindingKind = "binding_kind"
        case windowID = "window_id"
        case contextID = "context_id"
        case workspaceName = "workspace_name"
    }
}

private struct BindContextResponse: Decodable {
    let windows: [BindContextWindow]?
    let binding: BindContextBinding
    let error: String?
    let errorCode: String?

    enum CodingKeys: String, CodingKey {
        case windows, binding, error
        case errorCode = "error_code"
    }
}

enum ToolCallTimeoutPolicy: Equatable {
    case `default`
    case seconds(TimeInterval)
    case none
}

private final class MCPInitializationSettlementState: @unchecked Sendable {
    enum Outcome {
        case pending
        case completed
        case timedOut
        case callerCancelled
    }

    private let lock = NSLock()
    private var outcome: Outcome = .pending

    func claim(_ candidate: Outcome) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard case .pending = outcome else { return false }
        outcome = candidate
        return true
    }

    func finish() -> Outcome {
        lock.lock()
        defer { lock.unlock() }
        if case .pending = outcome {
            outcome = .completed
        }
        return outcome
    }
}

private final class CancellationDeliveryAuthorization: @unchecked Sendable {
    private enum State {
        case available
        case claimed
        case revoked
    }

    private let lock = NSLock()
    private var state: State = .available

    func claim() -> Bool {
        lock.withLock {
            guard case .available = state else { return false }
            state = .claimed
            return true
        }
    }

    func revoke() {
        lock.withLock {
            guard case .available = state else { return }
            state = .revoked
        }
    }
}

private final class CancellationDeliveryCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var delivered: Bool?
    private var continuation: CheckedContinuation<Bool, Never>?

    func install(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if let delivered {
            lock.unlock()
            continuation.resume(returning: delivered)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resolve(delivered: Bool) {
        lock.lock()
        guard self.delivered == nil else {
            lock.unlock()
            return
        }
        self.delivered = delivered
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: delivered)
    }
}

private final class ToolCatalogSharedTaskState<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var waiters: [UUID: CheckedContinuation<Value, Error>] = [:]
    private var cancelledWaiterIDs: Set<UUID> = []

    func install(
        waiterID: UUID,
        continuation: CheckedContinuation<Value, Error>
    ) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        if cancelledWaiterIDs.remove(waiterID) != nil {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        waiters[waiterID] = continuation
        lock.unlock()
    }

    func resolve(_ result: Result<Value, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let waiters = Array(waiters.values)
        self.waiters.removeAll()
        cancelledWaiterIDs.removeAll()
        lock.unlock()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    func cancel(waiterID: UUID) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        let continuation = waiters.removeValue(forKey: waiterID)
        if continuation == nil {
            cancelledWaiterIDs.insert(waiterID)
        }
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }
}

private final class ToolCatalogSharedTask<Value: Sendable>: @unchecked Sendable {
    private let state: ToolCatalogSharedTaskState<Value>
    private let task: Task<Value, Error>

    init(operation: @escaping @Sendable () async throws -> Value) {
        let state = ToolCatalogSharedTaskState<Value>()
        self.state = state
        task = Task {
            do {
                let value = try await operation()
                state.resolve(.success(value))
                return value
            } catch {
                state.resolve(.failure(error))
                throw error
            }
        }
    }

    func value() async throws -> Value {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.install(waiterID: waiterID, continuation: continuation)
            }
        } onCancel: {
            state.cancel(waiterID: waiterID)
        }
    }

    func cancel() {
        task.cancel()
    }
}

private struct ResolvedToolCallDeadline {
    let timeoutSeconds: TimeInterval?
    let startedAtNanoseconds: UInt64
    let expiresAtNanoseconds: UInt64?
    let wireEnvelope: MCPToolCallDeadlineEnvelope?
    let requestToolName: String
    let rewrittenRequestArguments: [String: Value]?
    let isSharedOrdinaryExportEnvelope: Bool

    func remainingNanoseconds(now: UInt64) -> UInt64? {
        guard let expiresAtNanoseconds else { return nil }
        return expiresAtNanoseconds > now ? expiresAtNanoseconds - now : 0
    }
}

private struct ConnectionSnapshot: Equatable {
    let clientIdentity: ObjectIdentifier
    let barrierIdentity: ObjectIdentifier
    let toolCatalogEpoch: UInt64
}

/// How one `agent_run` / `agent_explore` request relates to a server-side lifecycle wait.
/// Single owner of the operation rules used by both settings preflight and deadline math.
private struct AgentLifecycleWaitIntent: Equatable {
    let timeoutKey: String
    /// Omitting the timeout makes the server apply its configured subagent wait.
    let blocksWhenTimeoutOmitted: Bool
    /// The server performs setup before its wait begins, so the wait starts later than the request.
    let performsSetupBeforeWait: Bool
}

private enum ImplicitLifecycleSettingsPreflightOutcome {
    case pinned(Int)
    case compatibilityGuard
}

private final class ToolCallTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var isCancelled = false

    func install(_ task: Task<Void, Never>) {
        let shouldCancel = lock.withLock {
            guard !isCancelled else { return true }
            self.task = task
            return false
        }
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        let capturedTask = lock.withLock {
            isCancelled = true
            return self.task
        }
        capturedTask?.cancel()
    }
}

private final class ToolCallSettlementState: @unchecked Sendable {
    enum Outcome {
        case pending
        case completed
        case timedOut
        case callerCancelled
    }

    private let lock = NSLock()
    private struct CancellationDelivery {
        let task: Task<Void, Never>
        let authorization: CancellationDeliveryAuthorization
        let completion: CancellationDeliveryCompletion
    }

    private var outcome: Outcome = .pending
    private var responseResult: Result<CallTool.Result, Error>?
    private var registeredRequestID: ID?
    private var requestSendDidSucceed: Bool?
    private var requestSendContinuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var cancelledRequestSendWaiterIDs: Set<UUID> = []
    private var outcomeContinuation: CheckedContinuation<Outcome, Never>?
    private var cancellationDelivery: CancellationDelivery?

    func claim(
        _ candidate: Outcome,
        deliverCancellation: @escaping @Sendable (CancellationDeliveryAuthorization) async -> Bool?
    ) -> Bool {
        lock.lock()
        guard case .pending = outcome else {
            lock.unlock()
            return false
        }
        outcome = candidate
        let authorization = CancellationDeliveryAuthorization()
        let completion = CancellationDeliveryCompletion()
        let task = Task.detached {
            if let delivered = await deliverCancellation(authorization) {
                completion.resolve(delivered: delivered)
            }
        }
        cancellationDelivery = CancellationDelivery(
            task: task,
            authorization: authorization,
            completion: completion
        )
        let continuation = outcomeContinuation
        outcomeContinuation = nil
        lock.unlock()
        continuation?.resume(returning: candidate)
        return true
    }

    func recordRegisteredRequest(_ requestID: ID) -> Bool {
        lock.withLock {
            guard case .pending = outcome else { return false }
            registeredRequestID = requestID
            return true
        }
    }

    func registeredRequest() -> ID? {
        lock.withLock { registeredRequestID }
    }

    func recordRequestSendCompletion(succeeded: Bool) {
        let continuations = lock.withLock {
            guard requestSendDidSucceed == nil else { return [CheckedContinuation<Bool, Never>]() }
            requestSendDidSucceed = succeeded
            let continuations = Array(requestSendContinuations.values)
            requestSendContinuations.removeAll()
            cancelledRequestSendWaiterIDs.removeAll()
            return continuations
        }
        continuations.forEach { $0.resume(returning: succeeded) }
    }

    func waitForRequestSendCompletion(
        didSuspend: @escaping @Sendable () -> Void = {}
    ) async -> Bool {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let requestSendDidSucceed {
                    lock.unlock()
                    continuation.resume(returning: requestSendDidSucceed)
                } else if cancelledRequestSendWaiterIDs.remove(waiterID) != nil || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(returning: false)
                } else {
                    requestSendContinuations[waiterID] = continuation
                    lock.unlock()
                    didSuspend()
                }
            }
        } onCancel: {
            lock.lock()
            let continuation = requestSendContinuations.removeValue(forKey: waiterID)
            if continuation == nil, requestSendDidSucceed == nil {
                cancelledRequestSendWaiterIDs.insert(waiterID)
            }
            lock.unlock()
            continuation?.resume(returning: false)
        }
    }

    func complete(with result: Result<CallTool.Result, Error>) {
        lock.lock()
        guard case .pending = outcome else {
            lock.unlock()
            return
        }
        outcome = .completed
        responseResult = result
        let continuation = outcomeContinuation
        outcomeContinuation = nil
        lock.unlock()
        continuation?.resume(returning: .completed)
    }

    func waitForOutcome() async -> Outcome {
        await withCheckedContinuation { continuation in
            lock.lock()
            guard case .pending = outcome else {
                let outcome = outcome
                lock.unlock()
                continuation.resume(returning: outcome)
                return
            }
            outcomeContinuation = continuation
            lock.unlock()
        }
    }

    func completedResult() -> Result<CallTool.Result, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return responseResult
    }

    func waitForCancellationDelivery(
        timeoutNanoseconds: UInt64,
        timeoutSleep: @escaping @Sendable (UInt64) async throws -> Void,
        authorizationDidRevoke: @escaping @Sendable () async -> Void = {}
    ) async -> Bool {
        guard let cancellationDelivery = cancellationDeliverySnapshot() else { return true }
        let timeoutTask = Task {
            do {
                try await timeoutSleep(timeoutNanoseconds)
                // Revocation and the delivery task's claim share one lock, so expiry has
                // authority before the timeout result can resume the caller.
                cancellationDelivery.authorization.revoke()
                await authorizationDidRevoke()
                cancellationDelivery.completion.resolve(delivered: false)
            } catch {}
        }
        let delivered = await withCheckedContinuation { continuation in
            cancellationDelivery.completion.install(continuation)
        }
        timeoutTask.cancel()
        await timeoutTask.value
        if !delivered {
            cancellationDelivery.task.cancel()
        }
        return delivered
    }

    private func cancellationDeliverySnapshot() -> CancellationDelivery? {
        lock.lock()
        defer { lock.unlock() }
        return cancellationDelivery
    }
}

private struct RegisteredToolCall {
    let context: RequestContext<CallTool.Result>

    var requestID: ID {
        context.requestID
    }
}

private struct ToolListRefreshFlight {
    let id: UUID
    let catalogEpoch: UInt64
    let invalidationGeneration: UInt64
    let request: ToolCatalogSharedTask<(tools: [MCP.Tool], nextCursor: String?)>
}

/// Manages an interactive MCP client session with the RepoPrompt app.
actor InteractiveMCPClientSession {
    typealias TimeoutSleep = @Sendable (UInt64) async throws -> Void
    #if DEBUG
        typealias CancellationDeliveryOverride = @Sendable (MCP.Client, ID, String) async -> Void
    #endif

    static let cancellationDeliveryDrainTimeoutNanoseconds: UInt64 = 2_000_000_000

    private let sessionToken: String
    private let clientName: String
    private let logger: Logger
    private let timeoutSleep: TimeoutSleep
    private let timeoutNowNanoseconds: @Sendable () -> UInt64
    private let wallNowUnixMilliseconds: @Sendable () -> Int64
    private let cancellationDeliveryDrainSleep: TimeoutSleep
    private let cancellationDeliveryDrainTimeoutNanoseconds: UInt64

    private var client: MCP.Client?
    private var transport: (any Transport)?
    private var agentsMapTransport: BootstrapSocketMCPTransport?
    private var requestSendBarrier: MCPRequestSendBarrier?
    private var pendingToolCallResponseTasks: [UUID: Task<Void, Never>] = [:]
    private var cachedTools: [MCP.Tool] = []
    private var toolListFetched = false
    private var toolCatalogEpoch: UInt64 = 0
    private var toolListInvalidationGeneration: UInt64 = 0
    private var toolListRefreshFlight: ToolListRefreshFlight?
    private var defaultToolCallTimeout: ToolCallTimeoutPolicy = .default
    private(set) var toolsDirty = false
    private(set) var toolsChangeNoticePending = false

    #if DEBUG
        private let requestSendWillStart: (@Sendable () async -> Void)?
        private let requestSendDidRegister: (@Sendable () async -> Void)?
        private let requestSendCompletionWaitDidStart: (@Sendable () -> Void)?
        private let cancellationDeliveryAuthorizationDidRevoke: (@Sendable () async -> Void)?
        private let cancellationDeliveryDidFinish: (@Sendable () -> Void)?
        private let toolListRefreshWillAwait: (@Sendable () async -> Void)?
        private let cancellationDeliveryOverride: CancellationDeliveryOverride?
    #endif

    /// Server info from initialization
    private(set) var serverName: String?
    private(set) var serverVersion: String?

    /// Current window selection (if any)
    private(set) var selectedWindowID: Int?

    /// Canonical context binding injected on tool calls when set.
    private(set) var selectedContextID: String?

    /// If true, request raw JSON tool output (server skips markdown formatting).
    private var rawJSONEnabled: Bool = false

    /// If true, emit progress notifications to stderr (for exec mode).
    private var progressEnabled: Bool = false

    init(sessionToken: String, clientName: String, logger: Logger? = nil) {
        self.sessionToken = sessionToken
        self.clientName = clientName
        self.logger = logger ?? Logger(label: "mcp.interactive.session") { _ in
            SwiftLogNoOpLogHandler()
        }
        timeoutSleep = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        }
        timeoutNowNanoseconds = { DispatchTime.now().uptimeNanoseconds }
        wallNowUnixMilliseconds = {
            Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
        }
        cancellationDeliveryDrainSleep = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        }
        cancellationDeliveryDrainTimeoutNanoseconds = Self.cancellationDeliveryDrainTimeoutNanoseconds
        #if DEBUG
            requestSendWillStart = nil
            requestSendDidRegister = nil
            requestSendCompletionWaitDidStart = nil
            cancellationDeliveryAuthorizationDidRevoke = nil
            cancellationDeliveryDidFinish = nil
            toolListRefreshWillAwait = nil
            cancellationDeliveryOverride = nil
        #endif
    }

    #if DEBUG
        init(
            connectedClientForTesting client: MCP.Client,
            requestSendBarrier: MCPRequestSendBarrier,
            requestSendWillStart: (@Sendable () async -> Void)? = nil,
            requestSendDidRegister: (@Sendable () async -> Void)? = nil,
            requestSendCompletionWaitDidStart: (@Sendable () -> Void)? = nil,
            cancellationDeliveryAuthorizationDidRevoke: (@Sendable () async -> Void)? = nil,
            cancellationDeliveryDidFinish: (@Sendable () -> Void)? = nil,
            toolListRefreshWillAwait: (@Sendable () async -> Void)? = nil,
            cancellationDeliveryOverride: CancellationDeliveryOverride? = nil,
            timeoutSleep: @escaping TimeoutSleep = { nanoseconds in
                try await Task.sleep(nanoseconds: nanoseconds)
            },
            timeoutNowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
            wallNowUnixMilliseconds: @escaping @Sendable () -> Int64 = {
                Int64((Date().timeIntervalSince1970 * 1000).rounded(.down))
            },
            cancellationDeliveryDrainTimeoutNanoseconds: UInt64 = InteractiveMCPClientSession.cancellationDeliveryDrainTimeoutNanoseconds,
            cancellationDeliveryDrainSleep: @escaping TimeoutSleep = { nanoseconds in
                try await Task.sleep(nanoseconds: nanoseconds)
            }
        ) {
            sessionToken = "test-session"
            clientName = "test-client"
            logger = Logger(label: "mcp.interactive.session.tests") { _ in
                SwiftLogNoOpLogHandler()
            }
            self.timeoutSleep = timeoutSleep
            self.timeoutNowNanoseconds = timeoutNowNanoseconds
            self.wallNowUnixMilliseconds = wallNowUnixMilliseconds
            self.cancellationDeliveryDrainSleep = cancellationDeliveryDrainSleep
            self.cancellationDeliveryDrainTimeoutNanoseconds = cancellationDeliveryDrainTimeoutNanoseconds
            self.client = client
            self.requestSendBarrier = requestSendBarrier
            self.requestSendWillStart = requestSendWillStart
            self.requestSendDidRegister = requestSendDidRegister
            self.requestSendCompletionWaitDidStart = requestSendCompletionWaitDidStart
            self.cancellationDeliveryAuthorizationDidRevoke = cancellationDeliveryAuthorizationDidRevoke
            self.cancellationDeliveryDidFinish = cancellationDeliveryDidFinish
            self.toolListRefreshWillAwait = toolListRefreshWillAwait
            self.cancellationDeliveryOverride = cancellationDeliveryOverride
        }
    #endif

    // MARK: - Connection

    /// Connects to the RepoPrompt app via bootstrap socket and initializes MCP.
    func connect(fetchInitialTools: Bool = true, deadline: ContinuousClock.Instant? = nil) async throws {
        logger.debug("InteractiveMCPClientSession connecting...")
        resetToolCatalogForConnectionBoundary()

        // Perform bootstrap handshake and get connected FD
        let connectedFD = try await performBootstrapHandshake(
            socketURL: MCPFilesystemConstants.bootstrapSocketURL(), afterConnect: nil, deadline: deadline
        )
        logger.debug("Bootstrap handshake complete, FD=\(connectedFD)")

        // Create transport with the connected FD and observe completed request writes.
        let socketTransport: BootstrapSocketMCPTransport
        do {
            socketTransport = try BootstrapSocketMCPTransport(connectedFD: connectedFD, logger: logger)
        } catch let error as POSIXDescriptorConfigurationError {
            throw InteractiveSessionError.descriptorConfigurationFailed(errno: error.errnoValue)
        }
        if let deadline, clientName == AgentsMapDirectSend.clientName || clientName == ExternalClientSend.clientName {
            await socketTransport.setWriteDeadline(deadline)
            agentsMapTransport = socketTransport
        }
        let requestSendBarrier = MCPRequestSendBarrier()
        let transport = OrderedMCPTransport(
            underlying: socketTransport,
            requestSendBarrier: requestSendBarrier,
            logger: logger
        )

        // Create MCP client
        let client = MCP.Client(
            name: clientName,
            version: "1.0"
        )
        self.transport = transport
        self.requestSendBarrier = requestSendBarrier
        self.client = client
        logger.debug("Created MCP client '\(clientName)'")

        do {
            // Register for tool list changed notifications
            await client.onNotification(ToolListChangedNotification.self) { [weak self] _ in
                await self?.markToolsDirty()
            }

            // Standard MCP progress for calls that carry `_meta.progressToken`.
            await client.onNotification(ProgressNotification.self) { [weak self] notification in
                guard await self?.progressEnabled == true else { return }
                let params = notification.params
                let message = params.message ?? "Progress \(params.progress)"
                fputs("[progress] \(message)\n", stderr)
            }

            // RepoPrompt control progress remains as a compatibility path for
            // older app builds that do not emit standard MCP progress.
            await client.onNotification(CLIProgressNotification.self) { [weak self] message in
                guard await self?.progressEnabled == true else { return }
                let params = message.params
                fputs("[progress] \(params.tool): \(params.message)\n", stderr)
            }

            logger.debug("Calling MCP client.connect(transport)...")
            // Connect and initialize. Avoid returning Initialize.Result through a
            // throwing task group: Swift 6.2 release builds can abort in
            // swift_task_dealloc when that timeout race tears down a child task.
            let timeoutNanoseconds: UInt64
            if let deadline {
                let remaining = ContinuousClock.now.duration(to: deadline).components
                guard remaining.seconds >= 0, remaining.attoseconds >= 0,
                      remaining.seconds > 0 || remaining.attoseconds > 0
                else { throw InteractiveSessionError.bootstrapResponseTimeout }
                timeoutNanoseconds = Self.nanoseconds(
                    forTimeoutSeconds: Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
                )
            } else {
                timeoutNanoseconds = 10_000_000_000
            }
            let initResult = try await Self.awaitInitialization(
                timeoutNanoseconds: timeoutNanoseconds,
                timeoutSleep: timeoutSleep,
                interrupt: {
                    guard deadline != nil else { return }
                    // The SDK await is a pending-response continuation, not a cancellable read.
                    await socketTransport.disconnect()
                    await client.disconnect()
                }
            ) {
                try Task.checkCancellation()
                return try await client.connect(transport: transport)
            }
            if let deadline, ContinuousClock.now >= deadline {
                throw InteractiveSessionError.bootstrapResponseTimeout
            }
            logger.debug("MCP client connected successfully")

            // Store server info
            serverName = initResult.serverInfo.name
            serverVersion = initResult.serverInfo.version

            logger.debug("Connected to \(serverName ?? "unknown") v\(serverVersion ?? "?")")

            // Initial tool fetch. Exec mode can skip this and call known tools directly,
            // avoiding startup-time UI catalog work for single-shot commands.
            if fetchInitialTools {
                try await refreshTools()
            }
        } catch {
            await client.disconnect()
            await transport.disconnect()
            self.client = nil
            self.transport = nil
            agentsMapTransport = nil
            self.requestSendBarrier = nil
            resetToolCatalogForConnectionBoundary()
            serverName = nil
            serverVersion = nil
            throw error
        }
    }

    private static func awaitInitialization(
        timeoutNanoseconds: UInt64,
        timeoutSleep: @escaping TimeoutSleep,
        interrupt: @escaping @Sendable () async -> Void = {},
        operation: @escaping @Sendable () async throws -> Initialize.Result
    ) async throws -> Initialize.Result {
        let settlement = MCPInitializationSettlementState()
        let connectionTask = Task {
            try await operation()
        }
        let timeoutTask = Task {
            do {
                try await timeoutSleep(timeoutNanoseconds)
            } catch {
                return
            }
            if settlement.claim(.timedOut) {
                connectionTask.cancel()
                await interrupt()
            }
        }

        return try await withTaskCancellationHandler {
            let connectionResult: Result<Initialize.Result, Error>
            do {
                connectionResult = try await .success(connectionTask.value)
            } catch {
                connectionResult = .failure(error)
            }

            let outcome = settlement.finish()
            timeoutTask.cancel()
            await timeoutTask.value

            switch outcome {
            case .completed:
                return try connectionResult.get()
            case .timedOut:
                throw InteractiveSessionError.bootstrapResponseTimeout
            case .callerCancelled:
                throw CancellationError()
            case .pending:
                preconditionFailure("Connection task completion must settle initialization state")
            }
        } onCancel: {
            if settlement.claim(.callerCancelled) {
                connectionTask.cancel()
                Task { await interrupt() }
            }
            timeoutTask.cancel()
        }
    }

    #if DEBUG
        static func debugAwaitInitialization(
            timeoutNanoseconds: UInt64,
            timeoutSleep: @escaping TimeoutSleep,
            operation: @escaping @Sendable () async throws -> Initialize.Result
        ) async throws -> Initialize.Result {
            try await awaitInitialization(
                timeoutNanoseconds: timeoutNanoseconds,
                timeoutSleep: timeoutSleep,
                operation: operation
            )
        }
    #endif

    /// Disconnects from the MCP server.
    func disconnect() async {
        await client?.disconnect()
        await transport?.disconnect()
        let responseTasks = Array(pendingToolCallResponseTasks.values)
        pendingToolCallResponseTasks.removeAll()
        for task in responseTasks {
            task.cancel()
            await task.value
        }
        client = nil
        transport = nil
        agentsMapTransport = nil
        requestSendBarrier = nil
        resetToolCatalogForConnectionBoundary()
        logger.debug("Disconnected from MCP server")
    }

    private func resetToolCatalogForConnectionBoundary() {
        toolCatalogEpoch &+= 1
        toolListRefreshFlight?.request.cancel()
        toolListRefreshFlight = nil
        cachedTools = []
        toolListFetched = false
        toolsDirty = false
        toolsChangeNoticePending = false
    }

    func sendAgentsMapRequest(_ params: AgentsMapDirectSend.Request) async throws -> AgentsMapDirectSend.Response {
        try await sendDirectClientRequest { try await $0.send(AgentsMapSendMethod.request(params)) }
    }

    func sendExternalClientRequest(_ params: ExternalClientSend.Request) async throws -> ExternalClientSend.Response {
        try await sendDirectClientRequest { try await $0.send(ExternalClientSendMethod.request(params)) }
    }

    private func sendDirectClientRequest(
        _ send: (MCP.Client) async throws -> RequestContext<AgentsMapDirectSend.Response>
    ) async throws -> AgentsMapDirectSend.Response {
        guard let client, let agentsMapTransport, !Task.isCancelled else {
            throw AgentsMapDirectSendCLI.CallFailure.notSent
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(35))
        await agentsMapTransport.setWriteDeadline(deadline)
        guard !Task.isCancelled, ContinuousClock.now < deadline else {
            throw AgentsMapDirectSendCLI.CallFailure.notSent
        }
        let context: RequestContext<AgentsMapDirectSend.Response>
        do {
            context = try await send(client)
        } catch {
            throw AgentsMapDirectSendCLI.CallFailure.notSent
        }
        let response = ToolCatalogSharedTask { try await context.value }
        defer { response.cancel() }
        return try await withThrowingTaskGroup(of: AgentsMapDirectSend.Response.self) { group in
            group.addTask { try await response.value() }
            group.addTask {
                try await ContinuousClock().sleep(until: deadline)
                throw AgentsMapDirectSendCLI.CallFailure.outcomeUnknown
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw AgentsMapDirectSendCLI.CallFailure.outcomeUnknown }
            return value
        }
    }

    // MARK: - Tools

    /// Refreshes the tool list from the server. Concurrent callers coalesce onto one
    /// connection-scoped request so every caller observes the same successful catalog.
    @discardableResult
    func refreshTools() async throws -> [MCP.Tool] {
        while true {
            guard let client else {
                throw InteractiveSessionError.notConnected
            }

            let flight: ToolListRefreshFlight
            if let current = toolListRefreshFlight,
               current.catalogEpoch == toolCatalogEpoch
            {
                flight = current
            } else {
                let created = ToolListRefreshFlight(
                    id: UUID(),
                    catalogEpoch: toolCatalogEpoch,
                    invalidationGeneration: toolListInvalidationGeneration,
                    request: ToolCatalogSharedTask {
                        try await client.listTools()
                    }
                )
                toolListRefreshFlight = created
                flight = created
            }

            #if DEBUG
                if let toolListRefreshWillAwait {
                    await toolListRefreshWillAwait()
                }
            #endif

            do {
                let result = try await flight.request.value()
                guard flight.catalogEpoch == toolCatalogEpoch else {
                    clearToolListRefreshFlight(matching: flight.id)
                    if toolListFetched, !toolsDirty {
                        return cachedTools
                    }
                    logger.debug("Retrying tool list refresh after connection epoch changed")
                    continue
                }
                guard flight.invalidationGeneration == toolListInvalidationGeneration else {
                    clearToolListRefreshFlight(matching: flight.id)
                    logger.debug("Retrying tool list refresh after concurrent invalidation")
                    continue
                }

                clearToolListRefreshFlight(matching: flight.id)
                cachedTools = result.tools
                toolListFetched = true
                toolsDirty = false
                toolsChangeNoticePending = false

                logger.debug("Refreshed tools: \(cachedTools.count) available")
                return cachedTools
            } catch {
                if error is CancellationError, Task.isCancelled {
                    throw error
                }
                clearToolListRefreshFlight(matching: flight.id)
                if flight.catalogEpoch != toolCatalogEpoch {
                    if toolListFetched, !toolsDirty {
                        return cachedTools
                    }
                    logger.debug("Retrying failed tool list refresh on the current connection epoch")
                    continue
                }
                throw error
            }
        }
    }

    private func clearToolListRefreshFlight(matching id: UUID) {
        guard toolListRefreshFlight?.id == id else { return }
        toolListRefreshFlight = nil
    }

    /// Returns the cached tool list.
    func tools() -> [MCP.Tool] {
        cachedTools
    }

    /// Returns the cached tool catalog unless it has never been fetched or the server marked it dirty.
    @discardableResult
    func cachedToolsOrRefresh() async throws -> [MCP.Tool] {
        guard toolListFetched, !toolsDirty else {
            return try await refreshTools()
        }
        return cachedTools
    }

    /// Returns a specific tool by name.
    func tool(named name: String) -> MCP.Tool? {
        cachedTools.first { $0.name == name }
    }

    /// Marks the tool list as potentially stale.
    private func markToolsDirty() {
        toolListInvalidationGeneration &+= 1
        toolsDirty = true
        toolsChangeNoticePending = true
        logger.debug("Tool list marked dirty (server sent notification)")
    }

    /// Clears only the one-shot user notice after acknowledgement; the catalog stays dirty until refreshed.
    func acknowledgeToolsChanged() {
        toolsChangeNoticePending = false
    }

    // MARK: - Raw JSON Mode

    /// Enables/disables raw JSON output mode for tool calls.
    func setRawJSONEnabled(_ enabled: Bool) {
        rawJSONEnabled = enabled
    }

    /// Enables/disables progress notifications to stderr (for exec mode).
    func setProgressEnabled(_ enabled: Bool) {
        progressEnabled = enabled
    }

    /// Sets the default timeout for tool calls. Use `.none` to disable the CLI-side timeout.
    func setDefaultToolCallTimeout(_ policy: ToolCallTimeoutPolicy) {
        defaultToolCallTimeout = policy
    }

    // MARK: - Tool Calls

    /// Calls a tool with the given arguments.
    func callTool(
        name: String,
        arguments: [String: Value]?,
        timeout: ToolCallTimeoutPolicy = .default
    ) async throws -> CallTool.Result {
        guard let client, let requestSendBarrier else {
            throw InteractiveSessionError.notConnected
        }

        var args = arguments ?? [:]
        args.removeValue(forKey: MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey)
        // Resolve routing and timeout policy before the settings preflight can suspend, so a
        // concurrent selection change cannot retarget a call that was already under way.
        let effectivePolicy = effectiveTimeoutPolicy(timeout)
        let routedWindowID = selectedWindowID
        let routedContextID = selectedContextID
        var implicitLifecycleCompatibilityGuard: TimeInterval?
        if effectivePolicy == .default,
           let intent = Self.implicitBlockingLifecycleIntent(toolName: name, arguments: args)
        {
            let connectionSnapshot = makeConnectionSnapshot(
                client: client,
                requestSendBarrier: requestSendBarrier
            )
            switch try await performImplicitLifecycleSettingsPreflight(
                client: client,
                requestSendBarrier: requestSendBarrier,
                connectionSnapshot: connectionSnapshot
            ) {
            case let .pinned(seconds):
                args[intent.timeoutKey] = .int(seconds)
            case .compatibilityGuard:
                implicitLifecycleCompatibilityGuard = TimeInterval(
                    MCPTimeoutPolicy.maximumSupportedSubagentDefaultWaitSeconds
                )
            }
        }
        let deadlineStartedAtNanoseconds = timeoutNowNanoseconds()
        let resolvedDeadline = resolvedToolCallDeadline(
            effectivePolicy,
            toolName: name,
            arguments: args,
            startedAtNanoseconds: deadlineStartedAtNanoseconds,
            wallNowUnixMilliseconds: wallNowUnixMilliseconds(),
            implicitLifecycleCompatibilityGuard: implicitLifecycleCompatibilityGuard
        )
        if let rewrittenRequestArguments = resolvedDeadline.rewrittenRequestArguments {
            args = rewrittenRequestArguments
        }
        if let wireEnvelope = resolvedDeadline.wireEnvelope {
            args[MCPTimeoutPolicy.promptExportReservedEnvelopeArgumentKey] =
                MCPToolCallDeadlineEnvelopeValueCodec.encode(wireEnvelope)
        }

        // Inject hidden parameters if we have window selection
        let suppressWindowInjection = shouldSuppressWindowInjection(toolName: name, args: args)
        let suppressContextInjection = shouldSuppressContextInjection(toolName: name)
        if let routedWindowID, !suppressWindowInjection {
            args["_windowID"] = .int(routedWindowID)
        }
        if let routedContextID, args["context_id"] == nil, !suppressContextInjection {
            args["context_id"] = .string(routedContextID)
        }

        // Request raw JSON output from server formatter (skip markdown)
        if rawJSONEnabled, args["_rawJSON"] == nil {
            args["_rawJSON"] = .bool(true)
        }

        logger.debug("Calling tool: \(name)")
        let requestMetadata = progressEnabled
            ? Metadata(progressToken: .unique())
            : nil
        let request = CallTool.request(.init(
            name: resolvedDeadline.requestToolName,
            arguments: args.isEmpty ? nil : args,
            meta: requestMetadata
        ))
        let result: CallTool.Result
        if resolvedDeadline.isSharedOrdinaryExportEnvelope {
            result = try await performToolCall(
                request,
                client: client,
                requestSendBarrier: requestSendBarrier,
                toolName: name,
                deadline: resolvedDeadline
            )
        } else {
            let registeredCall = try await registerAndSendToolCall(
                request,
                client: client,
                requestSendBarrier: requestSendBarrier
            )
            result = try await awaitRegisteredToolCallResult(
                registeredCall,
                client: client,
                toolName: name,
                timeoutSeconds: resolvedDeadline.timeoutSeconds
            )
        }

        if result.isError != true, shouldClearWindowSelectionAfterCall(toolName: name, args: args) {
            selectedWindowID = nil
            logger.debug("Cleared window selection after open-in-new-window switch")
        }

        return result
    }

    private func registerAndSendToolCall(
        _ request: Request<CallTool>,
        client: MCP.Client,
        requestSendBarrier: MCPRequestSendBarrier
    ) async throws -> RegisteredToolCall {
        #if DEBUG
            if let requestSendWillStart {
                await requestSendWillStart()
            }
        #endif
        try Task.checkCancellation()
        await requestSendBarrier.register(requestID: request.id)
        do {
            let context = try await client.send(request)
            try await requestSendBarrier.waitUntilSent(requestID: request.id)
            return RegisteredToolCall(context: context)
        } catch {
            await requestSendBarrier.cancel(requestID: request.id)
            throw error
        }
    }

    private func registerAndSendSharedExportToolCall(
        _ request: Request<CallTool>,
        client: MCP.Client,
        requestSendBarrier: MCPRequestSendBarrier,
        settlement: ToolCallSettlementState
    ) async throws -> RegisteredToolCall {
        #if DEBUG
            if let requestSendWillStart {
                await requestSendWillStart()
            }
        #endif
        try Task.checkCancellation()
        await requestSendBarrier.register(requestID: request.id)
        guard settlement.recordRegisteredRequest(request.id) else {
            await requestSendBarrier.cancel(requestID: request.id)
            throw CancellationError()
        }
        #if DEBUG
            if let requestSendDidRegister {
                await requestSendDidRegister()
            }
        #endif
        do {
            let context = try await client.send(request)
            try await requestSendBarrier.waitUntilSent(requestID: request.id)
            settlement.recordRequestSendCompletion(succeeded: true)
            return RegisteredToolCall(context: context)
        } catch {
            await requestSendBarrier.cancel(requestID: request.id)
            settlement.recordRequestSendCompletion(succeeded: false)
            throw error
        }
    }

    private func awaitRegisteredToolCallResult(
        _ registeredCall: RegisteredToolCall,
        client: MCP.Client,
        toolName: String,
        timeoutSeconds: TimeInterval?
    ) async throws -> CallTool.Result {
        let settlement = ToolCallSettlementState()
        let responseTaskID = UUID()
        let responseTask = Task.detached { [weak self] in
            let result: Result<CallTool.Result, Error>
            do {
                result = try await .success(registeredCall.context.value)
            } catch {
                result = .failure(error)
            }
            settlement.complete(with: result)
            await self?.removeToolCallResponseTask(responseTaskID)
        }
        pendingToolCallResponseTasks[responseTaskID] = responseTask

        let timeoutTask = timeoutSeconds.map { seconds in
            Task { [timeoutSleep] in
                do {
                    try await timeoutSleep(Self.nanoseconds(forTimeoutSeconds: seconds))
                } catch {
                    return
                }
                _ = settlement.claim(.timedOut) { [weak self] authorization in
                    guard authorization.claim() else { return nil }
                    guard let self else { return true }
                    await deliverCancellation(
                        client: client,
                        requestID: registeredCall.requestID,
                        reason: "CLI tool call timed out after \(seconds) seconds"
                    )
                    return true
                }
            }
        }
        defer { timeoutTask?.cancel() }

        let outcome = await withTaskCancellationHandler {
            await settlement.waitForOutcome()
        } onCancel: {
            _ = settlement.claim(.callerCancelled) { [weak self] authorization in
                guard authorization.claim() else { return nil }
                guard let self else { return true }
                await deliverCancellation(
                    client: client,
                    requestID: registeredCall.requestID,
                    reason: "CLI caller cancelled tool request"
                )
                return true
            }
        }
        await waitForCancellationDeliveryIfNeeded(
            settlement: settlement,
            outcome: outcome,
            requestID: registeredCall.requestID,
            toolName: toolName
        )

        switch outcome {
        case .completed:
            guard let result = settlement.completedResult() else {
                throw InteractiveSessionError.cancelled
            }
            return try result.get()
        case .timedOut:
            throw InteractiveSessionError.toolCallTimeout(
                toolName: toolName,
                seconds: timeoutSeconds ?? 0
            )
        case .callerCancelled:
            throw CancellationError()
        case .pending:
            preconditionFailure("Tool-call outcome waiter resumed before settlement")
        }
    }

    private func performToolCall(
        _ request: Request<CallTool>,
        client: MCP.Client,
        requestSendBarrier: MCPRequestSendBarrier,
        toolName: String,
        deadline: ResolvedToolCallDeadline
    ) async throws -> CallTool.Result {
        let settlement = ToolCallSettlementState()
        let responseTaskID = UUID()
        let responseTaskBox = ToolCallTaskBox()
        let responseTask = Task { [weak self] in
            guard let self else { return }
            let result: Result<CallTool.Result, Error>
            do {
                let registeredCall = try await registerAndSendSharedExportToolCall(
                    request,
                    client: client,
                    requestSendBarrier: requestSendBarrier,
                    settlement: settlement
                )
                result = try await .success(registeredCall.context.value)
            } catch {
                result = .failure(error)
            }
            settlement.complete(with: result)
            await removeToolCallResponseTask(responseTaskID)
        }
        responseTaskBox.install(responseTask)
        pendingToolCallResponseTasks[responseTaskID] = responseTask

        let timeoutTask = deadline.remainingNanoseconds(now: timeoutNowNanoseconds()).map { remaining in
            Task { [timeoutSleep] in
                do {
                    try await timeoutSleep(remaining)
                } catch {
                    return
                }
                _ = settlement.claim(.timedOut) { [weak self] authorization in
                    await self?.cancelSharedExportRequest(
                        authorization: authorization,
                        client: client,
                        settlement: settlement,
                        responseTaskBox: responseTaskBox,
                        reason: "CLI tool call timed out after \(deadline.timeoutSeconds ?? 0) seconds"
                    )
                }
            }
        }
        defer { timeoutTask?.cancel() }

        let outcome = await withTaskCancellationHandler {
            await settlement.waitForOutcome()
        } onCancel: {
            _ = settlement.claim(.callerCancelled) { [weak self] authorization in
                await self?.cancelSharedExportRequest(
                    authorization: authorization,
                    client: client,
                    settlement: settlement,
                    responseTaskBox: responseTaskBox,
                    reason: "CLI caller cancelled tool request"
                )
            }
        }
        await waitForCancellationDeliveryIfNeeded(
            settlement: settlement,
            outcome: outcome,
            requestID: request.id,
            toolName: toolName
        )

        switch outcome {
        case .completed:
            guard let result = settlement.completedResult() else {
                throw InteractiveSessionError.cancelled
            }
            return try result.get()
        case .timedOut:
            throw InteractiveSessionError.toolCallTimeout(
                toolName: toolName,
                seconds: deadline.timeoutSeconds ?? 0
            )
        case .callerCancelled:
            throw CancellationError()
        case .pending:
            preconditionFailure("Tool-call outcome waiter resumed before settlement")
        }
    }

    private func removeToolCallResponseTask(_ id: UUID) {
        pendingToolCallResponseTasks.removeValue(forKey: id)
    }

    private func cancelSharedExportRequest(
        authorization: CancellationDeliveryAuthorization,
        client: MCP.Client,
        settlement: ToolCallSettlementState,
        responseTaskBox: ToolCallTaskBox,
        reason: String
    ) async -> Bool? {
        #if DEBUG
            defer { cancellationDeliveryDidFinish?() }
        #endif
        guard let requestID = settlement.registeredRequest() else {
            responseTaskBox.cancel()
            return true
        }
        #if DEBUG
            let requestSendCompletionWaitDidStart = requestSendCompletionWaitDidStart ?? {}
        #else
            let requestSendCompletionWaitDidStart: @Sendable () -> Void = {}
        #endif
        guard await settlement.waitForRequestSendCompletion(
            didSuspend: requestSendCompletionWaitDidStart
        ) else { return true }
        // Send completion and drain expiry may become runnable together; only the
        // authorization claim decides whether cancellation may begin. A denied claim
        // leaves timeout resolution to the task that revoked authorization.
        guard authorization.claim() else { return nil }
        await deliverCancellation(client: client, requestID: requestID, reason: reason)
        return true
    }

    private func deliverCancellation(
        client: MCP.Client,
        requestID: ID,
        reason: String
    ) async {
        #if DEBUG
            if let cancellationDeliveryOverride {
                await cancellationDeliveryOverride(client, requestID, reason)
                return
            }
        #endif
        try? await client.cancelRequest(requestID, reason: reason)
    }

    private func waitForCancellationDeliveryIfNeeded(
        settlement: ToolCallSettlementState,
        outcome: ToolCallSettlementState.Outcome,
        requestID: ID,
        toolName: String
    ) async {
        switch outcome {
        case .timedOut, .callerCancelled:
            break
        case .pending, .completed:
            return
        }
        #if DEBUG
            let authorizationDidRevoke = cancellationDeliveryAuthorizationDidRevoke ?? {}
        #else
            let authorizationDidRevoke: @Sendable () async -> Void = {}
        #endif
        let delivered = await settlement.waitForCancellationDelivery(
            timeoutNanoseconds: cancellationDeliveryDrainTimeoutNanoseconds,
            timeoutSleep: cancellationDeliveryDrainSleep,
            authorizationDidRevoke: authorizationDidRevoke
        )
        if !delivered {
            logger.warning("Timed out draining cancellation for tool \(toolName), request \(String(describing: requestID))")
        }
    }

    private static func nanoseconds(forTimeoutSeconds seconds: TimeInterval) -> UInt64 {
        let maxSeconds = Double(UInt64.max) / 1_000_000_000
        let clampedSeconds = min(seconds, maxSeconds)
        return UInt64((clampedSeconds * 1_000_000_000).rounded(.up))
    }

    private static func timeoutSeconds(forElapsedNanoseconds nanoseconds: UInt64) -> TimeInterval {
        TimeInterval(nanoseconds) / 1_000_000_000
    }

    private static func canonicalPromptContextDeadlineToolName(for toolName: String) -> String? {
        switch toolName {
        case "prompt", "discover_prompt":
            MCPWindowToolName.prompt
        case "workspace_context", "discover_workspace_context":
            MCPWindowToolName.workspaceContext
        default:
            nil
        }
    }

    private static func rewrittenPromptContextArguments(
        _ normalized: NormalizedArgs,
        originalArguments: [String: Value],
        originalToolName: String,
        canonicalToolName: String
    ) -> [String: Value] {
        var arguments = normalized.payload
        if let tabID = normalized.tabID { arguments["_tabID"] = .string(tabID.uuidString) }
        if let windowID = normalized.windowID { arguments["_windowID"] = .int(windowID) }
        if let contextID = normalized.contextID { arguments["context_id"] = .string(contextID.uuidString) }

        if normalized.rawJSON {
            arguments["_rawJSON"] = .bool(true)
        } else {
            // Marking only existing keys lets the normalizer itself decide which decoded wrapper
            // location is authoritative, while keeping absence distinct from explicit false.
            let presenceProbe = MCPToolArgsNormalizer.normalize(
                params: argumentsByMarkingPresentRawJSON(in: originalArguments),
                originalToolName: originalToolName,
                canonicalToolName: canonicalToolName
            )
            if presenceProbe.rawJSON { arguments["_rawJSON"] = .bool(false) }
        }
        return arguments
    }

    private static func argumentsByMarkingPresentRawJSON(
        in arguments: [String: Value]
    ) -> [String: Value] {
        var marked: [String: Value] = arguments.mapValues { value -> Value in
            if let object = value.objectValue {
                return .object(argumentsByMarkingPresentRawJSON(in: object))
            }
            if let string = value.stringValue,
               let object = Value.objectFromJSONString(string)
            {
                return .object(argumentsByMarkingPresentRawJSON(in: object))
            }
            return value
        }
        if marked["_rawJSON"] != nil { marked["_rawJSON"] = Value.bool(true) }
        return marked
    }

    private func resolvedToolCallDeadline(
        _ policy: ToolCallTimeoutPolicy,
        toolName: String,
        arguments: [String: Value],
        startedAtNanoseconds: UInt64,
        wallNowUnixMilliseconds: Int64,
        implicitLifecycleCompatibilityGuard: TimeInterval? = nil
    ) -> ResolvedToolCallDeadline {
        let canonicalToolName = Self.canonicalPromptContextDeadlineToolName(for: toolName)
        // Reuse domain normalization so every accepted wrapper shape enters the same
        // pre-registration deadline lifecycle as its direct argument form.
        let normalizedArguments: NormalizedArgs? = if let canonicalToolName {
            MCPToolArgsNormalizer.normalize(
                params: arguments,
                originalToolName: toolName,
                canonicalToolName: canonicalToolName
            )
        } else {
            nil
        }
        let normalizedOperationArguments = normalizedArguments?.payload ?? arguments
        let effectivePolicy = effectiveTimeoutPolicy(policy)
        let isPromptExport = canonicalToolName.map {
            MCPPromptContextOperation.parse(
                toolName: $0,
                arguments: normalizedOperationArguments
            ) == .export
        } ?? false
        let requestToolName = isPromptExport ? canonicalToolName ?? toolName : toolName
        let timeoutSeconds = resolvedTimeout(
            policy,
            toolName: requestToolName,
            arguments: arguments,
            implicitLifecycleCompatibilityGuard: implicitLifecycleCompatibilityGuard
        )
        let timeoutNanoseconds = timeoutSeconds.map(Self.nanoseconds(forTimeoutSeconds:))
        let expiresAtNanoseconds = timeoutNanoseconds.map {
            startedAtNanoseconds.addingReportingOverflow($0).overflow
                ? UInt64.max
                : startedAtNanoseconds + $0
        }
        let isOrdinaryDefaultExport = isPromptExport && effectivePolicy == .default
        let wireEnvelope: MCPToolCallDeadlineEnvelope?
        if isPromptExport {
            switch effectivePolicy {
            case .default:
                let envelopeMilliseconds = Int64(MCPTimeoutPolicy.promptExportTotalEnvelopeSeconds * 1000)
                let expiration = wallNowUnixMilliseconds.addingReportingOverflow(envelopeMilliseconds)
                wireEnvelope = MCPToolCallDeadlineEnvelope(
                    kind: .ordinaryPromptExportV1,
                    expiresAtUnixMilliseconds: expiration.overflow ? .max : expiration.partialValue,
                    timeoutMode: .ordinaryDefault
                )
            case .seconds:
                wireEnvelope = MCPToolCallDeadlineEnvelope(
                    kind: .ordinaryPromptExportV1,
                    timeoutMode: .explicitFinite
                )
            case .none:
                wireEnvelope = MCPToolCallDeadlineEnvelope(
                    kind: .ordinaryPromptExportV1,
                    timeoutMode: .explicitUnbounded
                )
            }
        } else {
            wireEnvelope = nil
        }
        let rewrittenRequestArguments: [String: Value]? = if requestToolName != toolName, let canonicalToolName, let normalizedArguments {
            Self.rewrittenPromptContextArguments(
                normalizedArguments,
                originalArguments: arguments,
                originalToolName: toolName,
                canonicalToolName: canonicalToolName
            )
        } else {
            nil
        }
        return ResolvedToolCallDeadline(
            timeoutSeconds: timeoutSeconds,
            startedAtNanoseconds: startedAtNanoseconds,
            expiresAtNanoseconds: expiresAtNanoseconds,
            wireEnvelope: wireEnvelope,
            requestToolName: requestToolName,
            rewrittenRequestArguments: rewrittenRequestArguments,
            isSharedOrdinaryExportEnvelope: isOrdinaryDefaultExport
        )
    }

    private func effectiveTimeoutPolicy(_ policy: ToolCallTimeoutPolicy) -> ToolCallTimeoutPolicy {
        switch policy {
        case .default:
            defaultToolCallTimeout
        case .seconds, .none:
            policy
        }
    }

    private func resolvedTimeout(
        _ policy: ToolCallTimeoutPolicy,
        toolName: String,
        arguments: [String: Value],
        implicitLifecycleCompatibilityGuard: TimeInterval? = nil
    ) -> TimeInterval? {
        switch effectiveTimeoutPolicy(policy) {
        case .default:
            if MCPTimeoutPolicy.cliDefaultUnboundedToolNames.contains(toolName) {
                return nil
            }
            if let semanticWaitSeconds = Self.semanticWaitSeconds(
                toolName: toolName,
                arguments: arguments,
                implicitLifecycleCompatibilityGuard: implicitLifecycleCompatibilityGuard
            ) {
                guard semanticWaitSeconds > 0 else { return nil }
                return max(
                    MCPTimeoutPolicy.cliDefaultToolCallTimeoutSeconds,
                    semanticWaitSeconds + MCPTimeoutPolicy.cliSemanticWaitResponseMarginSeconds
                )
            }
            return MCPTimeoutPolicy.cliDefaultToolCallTimeoutSeconds
        case let .seconds(seconds):
            return seconds.isFinite && seconds > 0 ? seconds : nil
        case .none:
            return nil
        }
    }

    private static func semanticWaitSeconds(
        toolName: String,
        arguments: [String: Value],
        implicitLifecycleCompatibilityGuard: TimeInterval? = nil
    ) -> TimeInterval? {
        switch toolName {
        case "agent_run", "agent_explore":
            agentLifecycleSemanticWaitSeconds(
                toolName: toolName,
                arguments: arguments,
                implicitLifecycleCompatibilityGuard: implicitLifecycleCompatibilityGuard
            )
        case "ask_user", "wait_for_next_user_instruction":
            explicitOnlySemanticWaitSeconds(arguments: arguments, timeoutKey: "timeout_seconds")
        default:
            nil
        }
    }

    private static func agentLifecycleSemanticWaitSeconds(
        toolName: String,
        arguments: [String: Value],
        implicitLifecycleCompatibilityGuard: TimeInterval? = nil
    ) -> TimeInterval? {
        guard let intent = agentLifecycleWaitIntent(toolName: toolName, arguments: arguments) else {
            return nil
        }
        let waitSeconds: TimeInterval?
        if isImplicitLifecycleTimeout(arguments: arguments, timeoutKey: intent.timeoutKey) {
            guard intent.blocksWhenTimeoutOmitted else { return nil }
            waitSeconds = implicitLifecycleCompatibilityGuard
                ?? MCPTimeoutPolicy.agentLifecycleDefaultWaitSeconds
        } else {
            waitSeconds = arguments[intent.timeoutKey].flatMap(parsedNonNegativeFiniteSeconds)
        }
        guard let waitSeconds, waitSeconds > 0, intent.performsSetupBeforeWait else {
            return waitSeconds
        }
        return waitSeconds + MCPTimeoutPolicy.agentLifecycleSetupAllowanceSeconds
    }

    private static func explicitOnlySemanticWaitSeconds(
        arguments: [String: Value],
        timeoutKey: String
    ) -> TimeInterval? {
        guard let value = arguments[timeoutKey] else { return nil }
        return parsedNonNegativeFiniteSeconds(value)
    }

    private static func parsedNonNegativeFiniteSeconds(_ value: Value) -> TimeInterval? {
        let seconds: TimeInterval? = switch value {
        case let .int(value):
            TimeInterval(value)
        case let .double(value):
            value
        case let .string(value):
            Double(value)
        default:
            nil
        }
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        return seconds
    }

    private static func parseBool(_ value: Value?) -> Bool? {
        switch value {
        case let .bool(boolValue):
            boolValue
        case let .string(stringValue):
            switch stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes":
                true
            case "false", "0", "no":
                false
            default:
                nil
            }
        case let .int(intValue):
            intValue != 0
        case let .double(doubleValue):
            doubleValue != 0
        case .null, .array, .object:
            nil
        default:
            nil
        }
    }

    private func makeConnectionSnapshot(
        client: MCP.Client,
        requestSendBarrier: MCPRequestSendBarrier
    ) -> ConnectionSnapshot {
        ConnectionSnapshot(
            clientIdentity: ObjectIdentifier(client),
            barrierIdentity: ObjectIdentifier(requestSendBarrier),
            toolCatalogEpoch: toolCatalogEpoch
        )
    }

    private func validateConnectionSnapshot(_ snapshot: ConnectionSnapshot) throws {
        guard let client, let requestSendBarrier else {
            throw InteractiveSessionError.notConnected
        }
        let current = makeConnectionSnapshot(client: client, requestSendBarrier: requestSendBarrier)
        guard current == snapshot else {
            throw InteractiveSessionError.connectionReset
        }
    }

    private static func isImplicitLifecycleTimeout(
        arguments: [String: Value],
        timeoutKey: String
    ) -> Bool {
        guard let value = arguments[timeoutKey] else { return true }
        if case .null = value { return true }
        return false
    }

    /// Server-side operation normalization: `agent_run` treats an absent or blank `op` as `wait`.
    private static func normalizedLifecycleOperation(_ value: Value?) -> String? {
        guard let operation = value?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !operation.isEmpty
        else {
            return nil
        }
        return operation
    }

    private static func agentLifecycleWaitIntent(
        toolName: String,
        arguments: [String: Value]
    ) -> AgentLifecycleWaitIntent? {
        guard toolName == "agent_run" || toolName == "agent_explore" else { return nil }

        switch normalizedLifecycleOperation(arguments["op"]) {
        case nil:
            // `agent_run` defaults a missing or blank operation to `wait`; `agent_explore` rejects it.
            guard toolName == "agent_run" else { return nil }
            return AgentLifecycleWaitIntent(
                timeoutKey: "timeout",
                blocksWhenTimeoutOmitted: true,
                performsSetupBeforeWait: false
            )
        case "wait":
            return AgentLifecycleWaitIntent(
                timeoutKey: "timeout",
                blocksWhenTimeoutOmitted: true,
                performsSetupBeforeWait: false
            )
        case "start":
            // A detached start returns before any wait, so neither the configured wait nor the
            // setup allowance applies to it.
            let waitsAfterLaunch = parseBool(arguments["detach"]) != true
            return AgentLifecycleWaitIntent(
                timeoutKey: "timeout",
                blocksWhenTimeoutOmitted: waitsAfterLaunch,
                performsSetupBeforeWait: waitsAfterLaunch
            )
        case let operation where operation == "steer" || operation == "respond":
            guard toolName == "agent_run" else { return nil }
            let shouldWait: Bool = if let explicit = parseBool(arguments["wait"]) {
                explicit
            } else if arguments["timeout_seconds"] != nil {
                true
            } else {
                false
            }
            guard shouldWait else { return nil }
            if operation == "respond", arguments["timeout_seconds"].flatMap(parsedNonNegativeFiniteSeconds) == 0 {
                return nil
            }
            return AgentLifecycleWaitIntent(
                timeoutKey: "timeout_seconds",
                blocksWhenTimeoutOmitted: true,
                performsSetupBeforeWait: true
            )
        default:
            return nil
        }
    }

    private static func implicitBlockingLifecycleIntent(
        toolName: String,
        arguments: [String: Value]
    ) -> AgentLifecycleWaitIntent? {
        guard let intent = agentLifecycleWaitIntent(toolName: toolName, arguments: arguments),
              intent.blocksWhenTimeoutOmitted,
              isImplicitLifecycleTimeout(arguments: arguments, timeoutKey: intent.timeoutKey)
        else {
            return nil
        }
        return intent
    }

    private static func jsonObjectFromToolResult(_ result: CallTool.Result) -> [String: Value]? {
        for block in result.content {
            if case let .text(text, _, _) = block,
               let object = Value.objectFromJSONString(text)
            {
                return object
            }
        }
        return nil
    }

    private static func parseSupportedSubagentDefaultWaitSeconds(from result: CallTool.Result) -> Int? {
        guard result.isError != true,
              let object = jsonObjectFromToolResult(result),
              let values = object["values"]?.objectValue,
              let raw = values[MCPTimeoutPolicy.subagentDefaultWaitSettingsKey]
        else {
            return nil
        }
        // Accept the whole-number double a JSON round-trip can produce, matching the
        // integer rule `app_settings` itself applies when validating this key.
        let seconds: Int? = switch raw {
        case let .int(value): value
        case let .double(value): Int(exactly: value)
        default: nil
        }
        guard let seconds, MCPTimeoutPolicy.isSupportedSubagentDefaultWaitSeconds(seconds) else {
            return nil
        }
        return seconds
    }

    /// Bounds registration, send, and response as one budget, so a stalled send barrier cannot
    /// keep an implicit lifecycle wait parked in preflight.
    private func sendSettingsRequestWithinBudget(
        _ request: Request<CallTool>,
        client: MCP.Client,
        requestSendBarrier: MCPRequestSendBarrier,
        budgetSeconds: TimeInterval
    ) async throws -> RegisteredToolCall {
        try await withThrowingTaskGroup(of: RegisteredToolCall?.self) { group in
            group.addTask { [self] in
                try await registerAndSendToolCall(
                    request,
                    client: client,
                    requestSendBarrier: requestSendBarrier
                )
            }
            group.addTask { [timeoutSleep] in
                try await timeoutSleep(Self.nanoseconds(forTimeoutSeconds: budgetSeconds))
                return nil
            }
            defer { group.cancelAll() }
            guard let registeredCall = try await group.next() ?? nil else {
                throw InteractiveSessionError.toolCallTimeout(
                    toolName: "app_settings",
                    seconds: budgetSeconds
                )
            }
            return registeredCall
        }
    }

    private func performImplicitLifecycleSettingsPreflight(
        client: MCP.Client,
        requestSendBarrier: MCPRequestSendBarrier,
        connectionSnapshot: ConnectionSnapshot
    ) async throws -> ImplicitLifecycleSettingsPreflightOutcome {
        try Task.checkCancellation()
        try validateConnectionSnapshot(connectionSnapshot)

        let settingsRequest = CallTool.request(.init(
            name: "app_settings",
            arguments: [
                "op": .string("get"),
                "keys": .array([.string(MCPTimeoutPolicy.subagentDefaultWaitSettingsKey)]),
                "_rawJSON": .bool(true)
            ]
        ))

        let budgetSeconds = MCPTimeoutPolicy.subagentDefaultWaitSettingsReadBudgetSeconds
        let startedAtNanoseconds = timeoutNowNanoseconds()
        let result: CallTool.Result
        do {
            let registeredCall = try await sendSettingsRequestWithinBudget(
                settingsRequest,
                client: client,
                requestSendBarrier: requestSendBarrier,
                budgetSeconds: budgetSeconds
            )
            let elapsedSeconds = Self.timeoutSeconds(
                forElapsedNanoseconds: timeoutNowNanoseconds() &- startedAtNanoseconds
            )
            result = try await awaitRegisteredToolCallResult(
                registeredCall,
                client: client,
                toolName: "app_settings",
                timeoutSeconds: max(0, budgetSeconds - elapsedSeconds)
            )
        } catch {
            // Caller cancellation and connection loss still abort the lifecycle call; every other
            // preflight failure — budget expiry, tool errors, servers without this setting — is a
            // failure to pin a preference, which the compatibility guard already covers.
            try Task.checkCancellation()
            try validateConnectionSnapshot(connectionSnapshot)
            return .compatibilityGuard
        }

        try Task.checkCancellation()
        try validateConnectionSnapshot(connectionSnapshot)

        if let seconds = Self.parseSupportedSubagentDefaultWaitSeconds(from: result) {
            return .pinned(seconds)
        }
        return .compatibilityGuard
    }

    #if DEBUG
        func test_resolvedToolCallTimeout(
            _ policy: ToolCallTimeoutPolicy = .default,
            toolName: String,
            arguments: [String: Value] = [:],
            implicitLifecycleCompatibilityGuard: TimeInterval? = nil
        ) -> TimeInterval? {
            resolvedTimeout(
                policy,
                toolName: toolName,
                arguments: arguments,
                implicitLifecycleCompatibilityGuard: implicitLifecycleCompatibilityGuard
            )
        }

        func test_resolvedToolCallDeadline(
            _ policy: ToolCallTimeoutPolicy = .default,
            toolName: String,
            arguments: [String: Value] = [:],
            startedAtNanoseconds: UInt64 = 0,
            wallNowUnixMilliseconds: Int64 = 0,
            implicitLifecycleCompatibilityGuard: TimeInterval? = nil
        ) -> (
            timeoutSeconds: TimeInterval?,
            expiresAtNanoseconds: UInt64?,
            wireEnvelope: MCPToolCallDeadlineEnvelope?,
            requestToolName: String,
            isSharedOrdinaryExportEnvelope: Bool
        ) {
            let resolved = resolvedToolCallDeadline(
                policy,
                toolName: toolName,
                arguments: arguments,
                startedAtNanoseconds: startedAtNanoseconds,
                wallNowUnixMilliseconds: wallNowUnixMilliseconds,
                implicitLifecycleCompatibilityGuard: implicitLifecycleCompatibilityGuard
            )
            return (
                resolved.timeoutSeconds,
                resolved.expiresAtNanoseconds,
                resolved.wireEnvelope,
                resolved.requestToolName,
                resolved.isSharedOrdinaryExportEnvelope
            )
        }

        func test_pendingToolCallResponseTaskCount() -> Int {
            pendingToolCallResponseTasks.count
        }

        func test_markToolsDirty() {
            markToolsDirty()
        }

        func test_implicitBlockingLifecycleIntent(
            toolName: String,
            arguments: [String: Value]
        ) -> String? {
            Self.implicitBlockingLifecycleIntent(toolName: toolName, arguments: arguments)?.timeoutKey
        }

        func test_replaceConnectedClient(
            _ client: MCP.Client,
            requestSendBarrier: MCPRequestSendBarrier
        ) {
            self.client = client
            transport = nil
            self.requestSendBarrier = requestSendBarrier
            resetToolCatalogForConnectionBoundary()
        }
    #endif

    private func shouldSuppressWindowInjection(toolName: String, args: [String: Value]) -> Bool {
        guard toolName != "bind_context" else { return true }
        guard toolName != "app_settings" else { return true }
        guard toolName == "manage_workspaces" else { return false }
        let action = args["action"]?.stringValue?.lowercased()
        guard action == "switch" || action == "create" else { return false }
        return args["open_in_new_window"]?.boolValue ?? false
    }

    private func shouldSuppressContextInjection(toolName: String) -> Bool {
        toolName == "bind_context" || toolName == "app_settings"
    }

    private func shouldClearWindowSelectionAfterCall(toolName: String, args: [String: Value]) -> Bool {
        guard toolName == "manage_workspaces" else { return false }
        return shouldSuppressWindowInjection(toolName: toolName, args: args)
    }

    func setSelectedContextID(_ contextID: String?) {
        selectedContextID = contextID?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func setSelectedWindowID(_ windowID: Int?) {
        selectedWindowID = windowID
    }

    // MARK: - Window Management

    /// Checks if a tool is available in the cached tools list.
    private func hasTool(named name: String) -> Bool {
        cachedTools.contains { $0.name == name }
    }

    /// Returns true when multiple windows are currently open.
    func isMultiWindowModeAvailable() async -> Bool {
        guard !toolListFetched || hasTool(named: "bind_context") else { return false }
        guard let state = try? await fetchBindContextState() else { return false }
        return (state.windows?.count ?? 0) > 1
    }

    /// Checks if a result indicates "tool not found" for a specific tool.
    private func isToolNotFoundResult(_ result: CallTool.Result, toolName: String) -> Bool {
        guard result.isError == true else { return false }
        let needle = "Tool not found: \(toolName)"
        return result.content.contains { block in
            if case let .text(t, _, _) = block { return t.contains(needle) }
            return false
        }
    }

    /// Returns a friendly message explaining single-window mode.
    private func singleWindowInfoMessage() -> String {
        """
        RepoPrompt is currently in single-window mode.

        The 'windows' and 'use' commands are only available when multiple
        RepoPrompt windows are open. With a single window, commands run
        directly without needing window selection.

        To use multi-window mode:
        1. Open another RepoPrompt window (⌘N or File > New Window)
        2. Run 'refresh' to update available tools
        3. Then 'windows' will show the available windows
        """
    }

    /// Lists available windows.
    func listWindows() async throws -> CallTool.Result {
        if toolListFetched, !hasTool(named: "bind_context") {
            return CallTool.Result(
                content: [.text(text: singleWindowInfoMessage(), annotations: nil, _meta: nil)],
                isError: false
            )
        }

        let result = try await callTool(name: "bind_context", arguments: [
            "op": .string("list")
        ], timeout: .seconds(20))
        if isToolNotFoundResult(result, toolName: "bind_context") {
            return CallTool.Result(
                content: [.text(text: singleWindowInfoMessage(), annotations: nil, _meta: nil)],
                isError: false
            )
        }
        return result
    }

    /// Selects a window for subsequent tool calls.
    func selectWindow(windowID: Int) async throws -> CallTool.Result {
        if toolListFetched, !hasTool(named: "bind_context") {
            return CallTool.Result(
                content: [.text(text: singleWindowInfoMessage(), annotations: nil, _meta: nil)],
                isError: false
            )
        }

        let result = try await callTool(name: "bind_context", arguments: [
            "op": .string("bind"),
            "window_id": .int(windowID)
        ], timeout: .seconds(20))

        if isToolNotFoundResult(result, toolName: "bind_context") {
            selectedWindowID = windowID
            selectedContextID = nil
            return CallTool.Result(
                content: [.text(text: "Selected window \(windowID) locally; subsequent tool calls will include _windowID=\(windowID).", annotations: nil, _meta: nil)],
                isError: false
            )
        }

        // If successful, remember the selection
        if result.isError != true {
            selectedWindowID = windowID
            selectedContextID = nil
            logger.debug("Selected window \(windowID)")
        }

        return result
    }

    func clearWindowSelection() async throws -> CallTool.Result {
        selectedWindowID = nil
        selectedContextID = nil
        // Return a synthetic success result — unbind was removed server-side
        // because the routing system always re-establishes affinity on the next call.
        return CallTool.Result(content: [.text(text: "Local window/context selection cleared.", annotations: nil, _meta: nil)], isError: false)
    }

    func establishStartupRouting(contextID: String?, tabID: String?, windowID: Int?) async throws {
        if let contextID {
            _ = try await bindContextID(contextID, windowID: windowID, requestRawJSON: true)
        } else if let tabID {
            _ = try await bindTab(selector: tabID, windowID: windowID, requestRawJSON: true)
        }
    }

    func bindContextID(
        _ contextID: String,
        windowID: Int? = nil,
        requestRawJSON: Bool = false
    ) async throws -> CallTool.Result {
        var args: [String: Value] = [
            "op": .string("bind"),
            "context_id": .string(contextID)
        ]
        if requestRawJSON {
            args["_rawJSON"] = .bool(true)
        }
        if let windowID {
            args["window_id"] = .int(windowID)
        }
        let result = try await callTool(name: "bind_context", arguments: args, timeout: .seconds(20))
        // Startup always requests structured output. Only change local routing after
        // confirming that the server accepted this exact context.
        if requestRawJSON {
            let binding = try confirmedBinding(from: result)
            guard binding.contextID?.uuidString.caseInsensitiveCompare(contextID) == .orderedSame else {
                throw InteractiveSessionError.handshakeFailed(reason: "bind_context returned a different context than requested")
            }
            selectedWindowID = binding.windowID ?? windowID ?? selectedWindowID
            selectedContextID = contextID
        } else if result.isError != true {
            let response = try? decodeBindContextResponse(from: result)
            guard response?.error == nil, response?.errorCode == nil else { return result }
            selectedWindowID = response?.binding.windowID ?? windowID ?? selectedWindowID
            selectedContextID = contextID
        }
        return result
    }

    func bindWorkingDirs(_ dirs: [String], windowID: Int? = nil) async throws -> CallTool.Result {
        var args: [String: Value] = [
            "op": .string("bind"),
            "working_dirs": .array(dirs.map { .string($0) })
        ]
        if let windowID {
            args["window_id"] = .int(windowID)
        }
        let result = try await callTool(name: "bind_context", arguments: args, timeout: .seconds(20))
        if result.isError != true, let response = try? decodeBindContextResponse(from: result) {
            selectedWindowID = response.binding.windowID ?? selectedWindowID ?? windowID
            selectedContextID = response.binding.contextID?.uuidString
        }
        return result
    }

    func bindTab(
        selector: String,
        windowID: Int? = nil,
        requestRawJSON: Bool = false
    ) async throws -> CallTool.Result {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw InteractiveSessionError.handshakeFailed(reason: "Empty context selector")
        }

        if let contextID = UUID(uuidString: trimmed) {
            return try await bindContextID(
                contextID.uuidString,
                windowID: windowID,
                requestRawJSON: requestRawJSON
            )
        }

        let preferredWindowID = windowID ?? selectedWindowID
        let state = try await fetchBindContextState(windowID: preferredWindowID)
        var matches: [(windowID: Int, tab: BindContextTab)] = []
        let lowerTrimmed = trimmed.lowercased()

        for window in state.windows ?? [] {
            for tab in window.tabs where tab.name == trimmed {
                matches.append((window.windowID, tab))
            }
        }
        if matches.isEmpty {
            for window in state.windows ?? [] {
                for tab in window.tabs where tab.name.lowercased() == lowerTrimmed {
                    matches.append((window.windowID, tab))
                }
            }
        }
        if matches.isEmpty {
            for window in state.windows ?? [] {
                for tab in window.tabs where tab.name.lowercased().hasPrefix(lowerTrimmed) {
                    matches.append((window.windowID, tab))
                }
            }
        }

        guard !matches.isEmpty else {
            throw InteractiveSessionError.handshakeFailed(reason: "Unknown compose tab '\(trimmed)'. Use 'windows' to discover context_id values.")
        }
        guard matches.count == 1, let match = matches.first else {
            let details = matches.map { "\($0.tab.name)@w\($0.windowID)" }.sorted().joined(separator: ", ")
            throw InteractiveSessionError.handshakeFailed(reason: "Ambiguous compose tab '\(trimmed)': \(details). Re-run with -w or use a context_id.")
        }

        return try await bindContextID(
            match.tab.contextID.uuidString,
            windowID: match.windowID,
            requestRawJSON: requestRawJSON
        )
    }

    func bindingStatus() async throws -> BindContextBinding {
        try await fetchBindContextState().binding
    }

    func syncBindingFromServer() async {
        guard let binding = try? await bindingStatus() else { return }
        selectedWindowID = binding.windowID
        selectedContextID = binding.contextID?.uuidString
    }

    private func fetchBindContextState(windowID: Int? = nil) async throws -> BindContextResponse {
        var args: [String: Value] = [
            "op": .string("list"),
            "_rawJSON": .bool(true)
        ]
        if let windowID {
            args["window_id"] = .int(windowID)
        }
        let result = try await callTool(name: "bind_context", arguments: args, timeout: .seconds(20))
        return try decodeBindContextResponse(from: result)
    }

    private func decodeBindContextResponse(from result: CallTool.Result) throws -> BindContextResponse {
        guard let text = result.content.compactMap({
            if case let .text(text, _, _) = $0 { return text }
            return nil
        }).first else {
            throw InteractiveSessionError.handshakeFailed(reason: "bind_context returned no text payload")
        }
        let data = Data(text.utf8)
        return try JSONDecoder().decode(BindContextResponse.self, from: data)
    }

    private func confirmedBinding(from result: CallTool.Result) throws -> BindContextBinding {
        guard result.isError != true else {
            let reason = result.content.compactMap {
                if case let .text(text, _, _) = $0 { return text }
                return nil
            }.first ?? "bind_context failed"
            throw InteractiveSessionError.handshakeFailed(reason: reason)
        }
        let response = try decodeBindContextResponse(from: result)
        // Authority refusals carry the unchanged (possibly previous) binding in a successful RPC.
        if let reason = response.error ?? response.errorCode {
            throw InteractiveSessionError.handshakeFailed(reason: reason)
        }
        return response.binding
    }

    // MARK: - Bootstrap Handshake

    #if DEBUG
        /// Test seam: drives the real handshake classification against a private directory,
        /// optionally mutating the socket between `connect()` and the post-connect validation.
        func test_performBootstrapHandshake(
            socketURL: URL,
            afterConnect: (@Sendable () -> Void)? = nil,
            deadline: ContinuousClock.Instant? = nil
        ) async throws -> Int32 {
            try await performBootstrapHandshake(socketURL: socketURL, afterConnect: afterConnect, deadline: deadline)
        }
    #endif

    /// Classification of a missing socket depends on *when* it is missing.
    ///
    /// The app never removes the bootstrap directory: a clean quit or MCP disable unlinks only
    /// the socket (and an in-process MCP restart releases the socket lock before the next
    /// listener re-acquires it). A socket that is already missing before `connect()` is
    /// therefore indistinguishable from a stopped app and stays the permanent `appNotRunning`.
    /// Only a socket that disappears or refuses during the connection attempt itself — present
    /// at validation, then gone at `connect()` or at the post-connect validation, or refusing as
    /// a stale inode — is the retryable `bootstrapSocketUnavailable`. Symlinks, non-sockets,
    /// wrong ownership or permissions, and replaced directories stay hard failures.
    private func performBootstrapHandshake(
        socketURL: URL,
        afterConnect: (@Sendable () -> Void)?,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> Int32 {
        let directory: MCPBootstrapDirectory
        do {
            directory = try MCPBootstrapDirectory.open(at: socketURL.deletingLastPathComponent())
            try directory.validateSocket(at: socketURL)
        } catch let error as MCPBootstrapDirectory.DirectoryError where error.isMissing {
            throw InteractiveSessionError.appNotRunning
        }

        // Create socket
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw InteractiveSessionError.socketCreationFailed(errno: errno)
        }
        var shouldCloseFD = true
        defer {
            if shouldCloseFD {
                POSIXDescriptorSupport.shutdownSocketReadWrite(fd)
                Darwin.close(fd)
            }
        }

        do {
            try POSIXDescriptorSupport.setCloseOnExec(fd)
        } catch let error as POSIXDescriptorConfigurationError {
            throw InteractiveSessionError.descriptorConfigurationFailed(errno: error.errnoValue)
        }

        // Disable SIGPIPE
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Set up socket address
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)

        let path = socketURL.path
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw InteractiveSessionError.pathTooLong
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { cstr in
                _ = strcpy(UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self), cstr)
            }
        }

        if let deadline {
            guard ContinuousClock.now < deadline else { throw InteractiveSessionError.bootstrapResponseTimeout }
            try NonBlockingFDWriter.setNonBlocking(fd: fd)
        }

        // A dedicated one-shot attempt never waits in a blocking connect or retries a full backlog.
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(fd, sockaddrPtr, addrLen)
            }
        }

        if connectResult < 0 {
            let err = errno
            if err == ECONNREFUSED || err == ENOENT {
                // The socket passed validation an instant ago but vanished or refused during the
                // connection attempt: its listener is mid-teardown or mid-restart (#294).
                throw InteractiveSessionError.bootstrapSocketUnavailable(errno: err)
            }
            throw InteractiveSessionError.connectFailed(errno: err)
        }

        #if DEBUG
            afterConnect?()
        #endif
        do {
            try directory.validateSocket(at: socketURL)
        } catch let error as MCPBootstrapDirectory.DirectoryError where error.isMissing {
            // Connected, then the pathname disappeared: the listener is tearing down.
            throw InteractiveSessionError.bootstrapSocketUnavailable(errno: ENOENT)
        }
        logger.debug("Connected to bootstrap socket")

        // Send handshake request
        try sendHandshakeRequest(fd: fd, deadline: deadline)

        // Read handshake response
        let response = try await readHandshakeResponse(
            fd: fd,
            deadline: deadline ?? ContinuousClock.now.advanced(
                by: .seconds(MCPBootstrapTiming.initialResponseTimeout)
            )
        )

        switch response.type {
        case "accepted":
            if (clientName == AgentsMapDirectSend.clientName && response.agentsMapDirectSendVersion != 1)
                || (clientName == ExternalClientSend.clientName && response.externalClientSendVersion != 1)
            {
                // Older apps can otherwise display their generic client approval before the
                // private method has a chance to return method-not-found.
                throw AgentsMapDirectSendCLI.CallFailure.unsupportedMethod
            }
            logger.debug("Bootstrap handshake accepted")
            shouldCloseFD = false
            return fd

        case "rejected":
            if response.errorCode == MCPBootstrapErrorCode.approvalDenied.rawValue {
                throw InteractiveSessionError.approvalDenied
            }
            throw InteractiveSessionError.handshakeFailed(reason: response.reason ?? "Rejected by server")

        default:
            throw InteractiveSessionError.handshakeFailed(reason: "Unknown response: \(response.type)")
        }
    }

    static func interactiveBootstrapRequest(
        sessionToken: String, clientName: String, environment: [String: String]
    ) throws -> MCPBootstrapRequest {
        // A provider child must not drop its ticket and present as an independent direct sender.
        if clientName == AgentsMapDirectSend.clientName || clientName == ExternalClientSend.clientName {
            guard environment[MCPBootstrapProtocol.runBindingTicketEnvironmentKey] == nil else {
                throw InteractiveSessionError.approvalDenied
            }
        }
        return MCPBootstrapRequest(
            sessionToken: sessionToken,
            clientPid: Int(getpid()),
            clientName: clientName,
            protocolVersion: MCPBootstrapProtocol.legacyCompatibleVersion
        )
    }

    private func sendHandshakeRequest(fd: Int32, deadline: ContinuousClock.Instant?) throws {
        let request = try Self.interactiveBootstrapRequest(
            sessionToken: sessionToken, clientName: clientName, environment: ProcessInfo.processInfo.environment
        )

        guard let jsonData = try? JSONEncoder().encode(request) else {
            throw InteractiveSessionError.handshakeFailed(reason: "Failed to encode request")
        }

        var payload = jsonData
        payload.append(UInt8(ascii: "\n"))

        do {
            try NonBlockingFDWriter.writeAll(
                payload,
                to: fd,
                stallTimeout: MCPBootstrapTiming.initialRequestWriteTimeout,
                absoluteDeadline: deadline
            )
        } catch let error as NonBlockingFDWriteError {
            switch error {
            case .cancelled:
                throw InteractiveSessionError.cancelled
            case let .fcntlFailed(errno):
                throw InteractiveSessionError.descriptorConfigurationFailed(errno: errno)
            case let .pollFailed(errno):
                throw InteractiveSessionError.pollFailed(errno: errno)
            case .localTimeout:
                throw InteractiveSessionError.writeFailed(errno: ETIMEDOUT)
            case .brokenPipe:
                throw InteractiveSessionError.writeFailed(errno: EPIPE)
            case let .writeFailed(errno, _, _):
                throw InteractiveSessionError.writeFailed(errno: errno)
            }
        }
    }

    private func readHandshakeResponse(
        fd: Int32,
        deadline: ContinuousClock.Instant
    ) async throws -> MCPBootstrapResponse {
        var buffer = Data()
        let readBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { readBuffer.deallocate() }

        while ContinuousClock.now < deadline {
            if Task.isCancelled {
                throw InteractiveSessionError.cancelled
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = remaining.seconds > 0
                ? 100 : Int32(clamping: remaining.attoseconds / 1_000_000_000_000_000)
            let pollResult = poll(&pfd, 1, min(100, max(1, milliseconds)))

            if pollResult < 0 {
                if errno == EINTR { continue }
                throw InteractiveSessionError.pollFailed(errno: errno)
            }

            if pollResult == 0 { continue }

            if pfd.revents & Int16(POLLHUP | POLLERR) != 0 {
                throw InteractiveSessionError.connectionReset
            }

            let bytesRead = Darwin.read(fd, readBuffer, 4096)
            if bytesRead <= 0 {
                if bytesRead < 0, errno == EAGAIN || errno == EINTR { continue }
                throw InteractiveSessionError.serverClosed
            }

            buffer.append(readBuffer, count: bytesRead)

            if let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let jsonData = buffer[..<newlineIndex]
                guard let response = try? JSONDecoder().decode(MCPBootstrapResponse.self, from: Data(jsonData)) else {
                    throw InteractiveSessionError.handshakeFailed(reason: "Invalid response JSON")
                }
                return response
            }
        }

        throw InteractiveSessionError.bootstrapResponseTimeout
    }
}

// MARK: - Errors

package enum InteractiveSessionError: Swift.Error, CustomStringConvertible {
    case notConnected
    case socketCreationFailed(errno: Int32)
    case descriptorConfigurationFailed(errno: Int32)
    case pathTooLong
    case connectFailed(errno: Int32)
    /// No bootstrap directory: the app is not running or MCP is disabled. Permanent until the
    /// user launches the app / enables MCP.
    case appNotRunning
    /// The bootstrap socket passed validation but disappeared (ENOENT) or refused (ECONNREFUSED)
    /// during the connection attempt: its listener is mid-teardown or mid-restart, or a stale
    /// socket was left behind. Transient; retry (for example with `--connect-wait`). A socket
    /// already missing before connecting is `appNotRunning`.
    case bootstrapSocketUnavailable(errno: Int32)
    case approvalDenied
    case handshakeFailed(reason: String)
    case bootstrapResponseTimeout
    case toolCallTimeout(toolName: String, seconds: TimeInterval)
    case connectionReset
    case serverClosed
    case writeFailed(errno: Int32)
    case pollFailed(errno: Int32)
    case cancelled

    package var description: String {
        switch self {
        case .notConnected:
            return "Not connected to MCP server"
        case let .socketCreationFailed(errno):
            return "Failed to create socket: \(errno)"
        case let .descriptorConfigurationFailed(errno):
            return "Failed to configure socket descriptor: \(errno)"
        case .pathTooLong:
            return "Socket path too long"
        case let .connectFailed(errno):
            if errno == EPERM || errno == EACCES {
                return "Failed to connect: permission denied (errno \(errno)). If running in a sandboxed environment (e.g., Codex), disable sandbox or grant socket access."
            } else if errno == ENOENT {
                return "Failed to connect: socket not found. Is RepoPrompt running with MCP enabled?"
            } else if errno == ECONNREFUSED {
                return "Failed to connect: connection refused. RepoPrompt may need to be restarted."
            }
            return "Failed to connect: \(errno)"
        case .appNotRunning:
            return "RepoPrompt app is not running or MCP is disabled"
        case let .bootstrapSocketUnavailable(errno):
            let cause = errno == ENOENT ? "disappeared while connecting" : "refused the connection"
            return "RepoPrompt's MCP bootstrap socket \(cause) (errno \(errno)). " +
                "Its MCP server is probably restarting or stopping; this is retryable. Retry shortly or pass " +
                "--connect-wait <seconds>; if it persists, relaunch RepoPrompt."
        case .approvalDenied:
            return "Connection approval was denied"
        case let .handshakeFailed(reason):
            return "Handshake failed: \(reason)"
        case .bootstrapResponseTimeout:
            return "Timed out waiting for RepoPrompt bootstrap response"
        case let .toolCallTimeout(toolName, seconds):
            let renderedSeconds = seconds.rounded(.down) == seconds ? String(Int(seconds)) : String(format: "%.1f", seconds)
            return "Timed out waiting for tool '\(toolName)' after \(renderedSeconds)s"
        case .connectionReset:
            return "Connection reset by server"
        case .serverClosed:
            return "Server closed connection"
        case let .writeFailed(errno):
            return "Write failed: \(errno)"
        case let .pollFailed(errno):
            return "Poll failed: \(errno)"
        case .cancelled:
            return "Operation cancelled"
        }
    }

    /// Connection failures that are part of a reconnect window (the app restarting its MCP
    /// server or answering its bootstrap handshake late) rather than a permanent
    /// "not running / MCP disabled / approval denied" state. Callers may retry these with
    /// bounded backoff; `appNotRunning` stays permanent until the user acts.
    package var isRetryableConnectionFailure: Bool {
        switch self {
        case .bootstrapSocketUnavailable, .bootstrapResponseTimeout:
            true
        default:
            false
        }
    }
}
