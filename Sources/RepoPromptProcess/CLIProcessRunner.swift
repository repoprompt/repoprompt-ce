import Darwin
import Foundation
import os
import RepoPromptFoundation

/// Separate diagnostic logger for deadlock debugging (independent of config.enableDebugLogging)
enum ProcessDiagnostics {
    static let enableLogging = false

    static func log(_ message: String) {
        guard enableLogging else { return }
        print("[ProcessDiagnostics] \(message)")
    }
}

/// Actor to coordinate gate release and prevent double-release
private actor GateReleaseCoordinator {
    private var released = false

    func markReleased() -> Bool {
        if released { return false }
        released = true
        return true
    }
}

/// Serializes bounded termination requests without owning the child's destructive reap.
/// The `ChildProcessExitObserver` remains the only waitpid owner; timeout and stream
/// cancellation share this actor so they cannot duplicate process-group escalation or
/// descendant cleanup.
private actor OwnedProcessTerminationCoordinator {
    private let observer: ChildProcessExitObserver
    private let processGroupID: pid_t?
    private var terminationTask: Task<Void, Never>?

    init(observer: ChildProcessExitObserver, processGroupID: pid_t?) {
        self.observer = observer
        self.processGroupID = processGroupID
    }

    func terminate(logger: @escaping @Sendable (String) -> Void) async {
        if let terminationTask {
            await terminationTask.value
            return
        }

        let task = Task.detached { [observer, processGroupID] in
            await ProcessTermination.terminateObservedProcessFamily(
                observer: observer,
                processGroupID: processGroupID,
                logger: logger
            )
        }
        terminationTask = task
        await task.value
    }
}

/// Idempotently closes the three parent-side descriptors for one spawned child.
/// The lock deduplicates close requests; it does not synchronize read/write
/// operations. The reaper/gate owner remains separate.
private final class ProcessDescriptorCleanup: @unchecked Sendable {
    private let process: SpawnedProcess
    private let lock = NSLock()
    private var stdinClosed = false
    private var stdoutClosed = false
    private var stderrClosed = false

    init(process: SpawnedProcess) {
        self.process = process
    }

    func closeInput() {
        guard markClosed(\.stdinClosed) else { return }
        process.stdin?.closeFile()
    }

    func closeOutput() {
        let shouldCloseStdout = markClosed(\.stdoutClosed)
        let shouldCloseStderr = markClosed(\.stderrClosed)
        if shouldCloseStdout { process.stdout.closeFile() }
        if shouldCloseStderr { process.stderr.closeFile() }
    }

    func closeAll() {
        closeInput()
        closeOutput()
    }

    private func markClosed(_ keyPath: ReferenceWritableKeyPath<ProcessDescriptorCleanup, Bool>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !self[keyPath: keyPath] else { return false }
        self[keyPath: keyPath] = true
        return true
    }
}

/// Owns stdin until DispatchIO closes it, including after a bounded caller return.
/// DispatchIO serializes channel operations; its cleanup callback alone closes the handle.
private final class ProcessInputWriter: @unchecked Sendable {
    private let channel: DispatchIO
    private let queue = DispatchQueue(label: "RepoPromptProcess.bufferedInput")

    init(fileHandle: FileHandle, data: Data?) {
        channel = DispatchIO(type: .stream, fileDescriptor: fileHandle.fileDescriptor, queue: queue) { _ in
            try? fileHandle.close()
        }
        if let data, !data.isEmpty {
            let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
            let channel = channel
            channel.write(offset: 0, data: bytes, queue: queue) { done, _, _ in
                if done { channel.close() }
            }
        } else {
            channel.close()
        }
    }

    func stop() {
        channel.close(flags: .stop)
    }
}

/// Resolves a reader drain/deadline race once, without awaiting an uncancellable loser.
private final class ProcessDrainCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func finish(_ drained: Bool) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: drained)
    }
}

/// Global cache: remember the absolute path to a command once we've
/// successfully launched it at least once. This avoids repeating
/// interactive-shell lookups (which are relatively expensive).
private actor ResolvedCommandCache {
    static let shared = ResolvedCommandCache()
    private var map: [String: String] = [:] // command -> absolute path
    func get(for command: String) -> String? {
        map[command]
    }

    func put(_ path: String, for command: String) {
        map[command] = path
    }

    func invalidate(_ command: String? = nil) {
        if let command { map.removeValue(forKey: command) } else { map.removeAll() }
    }
}

/// Diagnostics logger for lifecycle gate operations
enum LifecycleGateDiagnostics {
    static let enableLogging = false

    static func log(_ message: String) {
        guard enableLogging else { return }
        print("[LifecycleGate] \(message)")
    }
}

package enum CLIProcessRunnerError: Error, LocalizedError {
    case commandNotFound(String)
    case spawnFailed(String)
    case inputEncodingFailed
    case inputWriteFailed(String)
    case waitFailed(String)

    package var errorDescription: String? {
        switch self {
        case let .commandNotFound(command):
            "Command not found: \(command)"
        case let .spawnFailed(message):
            message
        case .inputEncodingFailed:
            "Failed to encode input for process"
        case let .inputWriteFailed(message):
            message
        case let .waitFailed(message):
            "waitpid failed: \(message)"
        }
    }
}

package final class CLIProcessRunner: Sendable {
    package struct Result {
        package let stdout: Data
        package let stderr: Data
        package let status: Int32
        package let timedOut: Bool
    }

    package enum OutputFlagMode {
        case auto(CLIOutputFormat)
        case none
        case custom([String])
    }

    package enum StreamEvent {
        case stdout(Data)
        case stderr(Data)
        case terminated(status: Int32, timedOut: Bool)
    }

    let config: CLIProcessConfiguration
    private let registry = ProcessRegistry()
    private let gate: TaskSemaphore
    private let processExitObserverFactory: @Sendable (pid_t) -> ChildProcessExitObserver
    private let beforeOutputRead: (@Sendable () -> Void)?
    private let beforeOutputDrain: (@Sendable () -> Void)?
    private let outputDrainTimeout: TimeInterval

    package init(
        config: CLIProcessConfiguration,
        concurrencyLimit: Int = 1,
        processExitObserverFactory: @escaping @Sendable (pid_t) -> ChildProcessExitObserver = { pid in
            ChildProcessExitObserver(pid: pid)
        },
        beforeOutputRead: (@Sendable () -> Void)? = nil,
        beforeOutputDrain: (@Sendable () -> Void)? = nil,
        outputDrainTimeout: TimeInterval = 5
    ) {
        precondition(outputDrainTimeout.isFinite && outputDrainTimeout >= 0 && outputDrainTimeout < Double(Int64.max) / 1_000_000_000)
        self.config = config
        gate = TaskSemaphore(max(concurrencyLimit, 1))
        self.processExitObserverFactory = processExitObserverFactory
        self.beforeOutputRead = beforeOutputRead
        self.beforeOutputDrain = beforeOutputDrain
        self.outputDrainTimeout = outputDrainTimeout
    }

    @inline(__always)
    private func cancelEarlyReleasingGate(phase: String) async throws {
        if Task.isCancelled {
            ProcessDiagnostics.log("🛑 [CANCEL] \(phase); releasing gate")
            await gate.release()
            throw CancellationError()
        }
    }

    @inline(__always)
    private static func isRunnableExecutable(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return access(path, X_OK) == 0
    }

    /// Runs the command to completion with buffered output.
    ///
    /// `onProcessStarted` and `onProcessExited` observe the child's lifetime. Both run
    /// sequentially on the caller's task and should return quickly: `onProcessExited`
    /// delays the output drain. `onProcessStarted` fires once after spawn succeeds and never
    /// fires when launch policy, environment construction, command resolution, or spawn fails.
    /// `onProcessExited` then fires exactly once after the waiter settles (normal exit, timeout,
    /// wait failure, or cancellation with `cancelChildOnTaskCancellation`), before drain.
    package func run(
        args: [String],
        stdin: String?,
        outputMode: OutputFlagMode = .auto(.json),
        timeout: TimeInterval?,
        timeoutCleanupPolicy: ProcessTermination.TimeoutCleanupPolicy? = nil,
        additionalEnvironment: [String: String] = [:],
        additionalRemovedKeys: Set<String> = [],
        environmentFilter: CLIProcessConfiguration.EnvironmentFilter? = nil,
        cancelChildOnTaskCancellation: Bool = false,
        onProcessStarted: (@Sendable (pid_t) async -> Void)? = nil,
        onProcessExited: (@Sendable (pid_t) async -> Void)? = nil
    ) async throws -> Result {
        if config.processPurpose == .provider {
            try ProviderProcessLaunchPolicy.check(allowsLaunchInTests: config.allowsProviderProcessLaunchForTesting)
        }
        return try await gate.withPermit { [self] in
            let environment = await resolvedEnvironment(
                additionalEnvironment: additionalEnvironment,
                additionalRemovedKeys: additionalRemovedKeys,
                environmentFilter: environmentFilter
            )
            // Prefer a previously successful absolute path for this command.
            let resolvedCommand: String = await {
                if let cached = await ResolvedCommandCache.shared.get(for: config.command),
                   Self.isRunnableExecutable(cached)
                {
                    log("Using cached command path for \(config.command): \(cached)")
                    return cached
                }
                log("Resolving command: \(config.command)")
                return CommandPathResolver.resolve(
                    config.command,
                    environment: environment,
                    additionalPaths: config.additionalPaths,
                    logger: { [weak self] message in
                        self?.log(message)
                    },
                    preferredBasenames: (config.resolveCandidates?.isEmpty == false ? config.resolveCandidates : [config.command]),
                    shellLookupMode: config.shellLookupMode
                )
            }()
            let workingDirectory = CommandPathResolver.expandPath(config.workingDirectory, environment: environment)
            log("Using working directory: \(workingDirectory)")
            var arguments = config.commandSuffix + args
            switch outputMode {
            case let .auto(format):
                if let existing = arguments.firstIndex(of: "--output-format") {
                    let valueIndex = arguments.index(after: existing)
                    if valueIndex < arguments.count {
                        arguments[valueIndex] = format.rawValue
                    } else {
                        arguments.append(format.rawValue)
                    }
                } else {
                    arguments.append(contentsOf: format.tokens)
                }
            case .none:
                break
            case let .custom(tokens):
                arguments.append(contentsOf: tokens)
            }
            var resolvedIsDirectory: ObjCBool = false
            if resolvedCommand.contains("/"),
               FileManager.default.fileExists(atPath: resolvedCommand, isDirectory: &resolvedIsDirectory),
               resolvedIsDirectory.boolValue
            {
                log("Resolved command is a directory; refusing to execute: \(resolvedCommand)")
                throw CLIProcessRunnerError.commandNotFound(resolvedCommand)
            }
            if config.enableDebugLogging {
                let sensitiveFlags: Set = [
                    "--append-system-prompt",
                    "--system-prompt",
                    "--prompt"
                ]
                let sanitizedArgs = arguments.enumerated().map { index, arg -> String in
                    if index > 0, sensitiveFlags.contains(arguments[index - 1]) {
                        return "<redacted>"
                    }
                    if arg.contains("REPOPROMPT_MCP_RUN_BINDING_TICKET") || arg.contains("<file_map>")
                        || arg.contains("<user_instructions>")
                        || arg.contains("<discover_instructions>")
                        || arg.contains("<metadata>")
                        || arg.contains("\n")
                        || arg.count > 120
                    {
                        return "<redacted>"
                    }
                    return arg
                }
                log("Launching \(resolvedCommand) with arguments: \(sanitizedArgs)")
            } else {
                log("Launching \(resolvedCommand)")
            }
            let spawned: SpawnedProcess
            do {
                spawned = try ProcessLauncher.spawn(
                    command: resolvedCommand,
                    arguments: arguments,
                    environment: environment,
                    workingDirectory: workingDirectory,
                    purpose: config.processPurpose,
                    allowsProviderProcessLaunchForTesting: config.allowsProviderProcessLaunchForTesting
                )
            } catch let launcherError as ProcessLauncherError {
                log("Failed to spawn \(resolvedCommand): \(launcherError)")
                throw mapLauncherError(launcherError, command: resolvedCommand, workingDirectory: workingDirectory)
            } catch {
                log("Failed to launch \(resolvedCommand): \(error)")
                throw error
            }
            let stdoutCapture = ShellOutputCapture(fileHandle: spawned.stdout, beforeRead: beforeOutputRead)
            let stderrCapture = ShellOutputCapture(fileHandle: spawned.stderr, beforeRead: beforeOutputRead)
            let inputData = stdin?.data(using: .utf8)
            if let inputData, config.logStdinSampleBytes > 0, let collector = config.logCollector,
               let (sample, truncated) = makeUTF8Sample(from: inputData, limit: config.logStdinSampleBytes)
            {
                collector.appendSection(title: "STDIN (sample)", content: sample + (truncated ? "…" : ""))
            }
            let inputWriter = spawned.stdin.map { ProcessInputWriter(fileHandle: $0, data: inputData) }
            return try await AsyncScope.withCleanup {
                await registry.add(spawned)
            } cleanup: {
                inputWriter?.stop()
                stdoutCapture.stop()
                stderrCapture.stop()
                _ = await registry.remove(pid: spawned.pid)
            } operation: {
                // The waiter remains the sole owner of child termination and reaping.
                let waitTask = Task.detached { () throws -> (Int32, Bool) in
                    // Use async, cooperative waiting to avoid blocking the pool
                    try await Self.waitForTerminationAsync(
                        pid: spawned.pid,
                        processGroupID: spawned.processGroupID,
                        timeout: timeout,
                        timeoutCleanupPolicy: timeoutCleanupPolicy
                    ) { [weak self] warning in
                        self?.log(warning)
                    }
                }

                await onProcessStarted?(spawned.pid)
                let waitAndDrain = {
                    let waited = await waitTask.result
                    // The waiter settles only after the child is terminated and reaped.
                    await onProcessExited?(spawned.pid)
                    let (status, timedOut) = try waited.get()
                    inputWriter?.stop()
                    if cancelChildOnTaskCancellation { try Task.checkCancellation() }
                    let deadline = DispatchTime.now() + self.outputDrainTimeout
                    self.beforeOutputDrain?()
                    let captured: (Data, Data)? = await withCheckedContinuation { continuation in
                        DispatchQueue.global(qos: .userInitiated).async {
                            guard let stdout = stdoutCapture.drainedData(deadline: deadline),
                                  let stderr = stderrCapture.drainedData(deadline: deadline)
                            else { continuation.resume(returning: nil)
                                return
                            }
                            continuation.resume(returning: (stdout, stderr))
                        }
                    }
                    if cancelChildOnTaskCancellation { try Task.checkCancellation() }
                    guard let (stdout, stderr) = captured else {
                        throw CLIProcessRunnerError.waitFailed("Output readers for owned process \(spawned.pid) did not drain successfully before deadline")
                    }
                    return (status, timedOut, stdout, stderr)
                }
                let (status, timedOut, stdoutData, stderrData) = try await withTaskCancellationHandler {
                    try await waitAndDrain()
                } onCancel: {
                    guard cancelChildOnTaskCancellation else { return }
                    inputWriter?.stop()
                    stdoutCapture.stop()
                    stderrCapture.stop()
                    waitTask.cancel()
                }
                if !stdoutData.isEmpty {
                    config.logCollector?.appendDataSection(title: "STDOUT", data: stdoutData)
                }
                if !stderrData.isEmpty {
                    config.logCollector?.appendDataSection(title: "STDERR", data: stderrData)
                }
                log("Process \(spawned.pid) exited with status \(status) (timed out: \(timedOut))")
                // On success, memorize the absolute path for next time.
                if status == 0, !timedOut, resolvedCommand.contains("/"),
                   Self.isRunnableExecutable(resolvedCommand)
                {
                    await ResolvedCommandCache.shared.put(resolvedCommand, for: config.command)
                }
                return Result(stdout: stdoutData, stderr: stderrData, status: status, timedOut: timedOut)
            }
        }
    }

    package func runStreaming(
        args: [String],
        stdin: String?,
        outputMode: OutputFlagMode = .auto(.streamJson),
        timeout: TimeInterval?,
        additionalEnvironment: [String: String] = [:],
        additionalRemovedKeys: Set<String> = [],
        onProcessStarted: (@Sendable (pid_t) async -> Void)? = nil,
        onProcessTerminated: (@Sendable (pid_t) async -> Void)? = nil
    ) async throws -> AsyncThrowingStream<StreamEvent, Error> {
        if config.processPurpose == .provider {
            try ProviderProcessLaunchPolicy.check(allowsLaunchInTests: config.allowsProviderProcessLaunchForTesting)
        }
        // Hold the permit for the entire lifetime of the child process
        ProcessDiagnostics.log("🔵 [GATE] Acquiring gate...")
        guard await gate.acquire() else { throw CancellationError() }
        ProcessDiagnostics.log("🟢 [GATE] Acquired")

        // If the caller cancelled before we even start heavy work, bail out now.
        try await cancelEarlyReleasingGate(phase: "after acquiring gate")

        let environment = await resolvedEnvironment(
            additionalEnvironment: additionalEnvironment,
            additionalRemovedKeys: additionalRemovedKeys
        )

        // Cancellation can happen while we were building environment; check again.
        try await cancelEarlyReleasingGate(phase: "after env/compose")
        let resolvedCommand: String = await {
            if let cached = await ResolvedCommandCache.shared.get(for: config.command),
               Self.isRunnableExecutable(cached)
            {
                log("Using cached command path for \(config.command): \(cached)")
                return cached
            }
            log("Resolving command: \(config.command)")
            return CommandPathResolver.resolve(
                config.command,
                environment: environment,
                additionalPaths: config.additionalPaths,
                logger: { [weak self] message in
                    self?.log(message)
                },
                preferredBasenames: (config.resolveCandidates?.isEmpty == false ? config.resolveCandidates : [config.command]),
                shellLookupMode: config.shellLookupMode
            )
        }()

        // Command resolution (which can spawn an interactive shell) finished; check again.
        try await cancelEarlyReleasingGate(phase: "after command resolve")

        let workingDirectory = CommandPathResolver.expandPath(config.workingDirectory, environment: environment)
        log("Using working directory: \(workingDirectory)")
        var arguments = config.commandSuffix + args
        switch outputMode {
        case let .auto(format):
            if let existing = arguments.firstIndex(of: "--output-format") {
                let valueIndex = arguments.index(after: existing)
                if valueIndex < arguments.count {
                    arguments[valueIndex] = format.rawValue
                } else {
                    arguments.append(format.rawValue)
                }
            } else {
                arguments.append(contentsOf: format.tokens)
            }
        case .none:
            break
        case let .custom(tokens):
            arguments.append(contentsOf: tokens)
        }
        var resolvedIsDirectory: ObjCBool = false
        if resolvedCommand.contains("/"),
           FileManager.default.fileExists(atPath: resolvedCommand, isDirectory: &resolvedIsDirectory),
           resolvedIsDirectory.boolValue
        {
            log("Resolved command is a directory; refusing to execute: \(resolvedCommand)")
            await gate.release()
            throw CLIProcessRunnerError.commandNotFound(resolvedCommand)
        }
        if config.enableDebugLogging {
            let sensitiveFlags: Set = [
                "--append-system-prompt",
                "--system-prompt",
                "--prompt"
            ]
            let sanitizedArgs = arguments.enumerated().map { index, arg -> String in
                if index > 0, sensitiveFlags.contains(arguments[index - 1]) {
                    return "<redacted>"
                }
                if arg.contains("REPOPROMPT_MCP_RUN_BINDING_TICKET") || arg.contains("<file_map>")
                    || arg.contains("<user_instructions>")
                    || arg.contains("<discover_instructions>")
                    || arg.contains("<metadata>")
                    || arg.contains("\n")
                    || arg.count > 120
                {
                    return "<redacted>"
                }
                return arg
            }
            log("Launching \(resolvedCommand) with arguments: \(sanitizedArgs)")
        } else {
            log("Launching \(resolvedCommand)")
        }
        // Absolutely last chance before we actually spawn the child process.
        try await cancelEarlyReleasingGate(phase: "pre-spawn")

        let spawned: SpawnedProcess
        do {
            spawned = try ProcessLauncher.spawn(
                command: resolvedCommand,
                arguments: arguments,
                environment: environment,
                workingDirectory: workingDirectory,
                purpose: config.processPurpose,
                allowsProviderProcessLaunchForTesting: config.allowsProviderProcessLaunchForTesting
            )
        } catch let launcherError as ProcessLauncherError {
            log("Failed to spawn \(resolvedCommand): \(launcherError)")
            ProcessDiagnostics.log("🔴 [GATE] Releasing after spawn failure")
            await gate.release()
            throw mapLauncherError(launcherError, command: resolvedCommand, workingDirectory: workingDirectory)
        } catch {
            log("Failed to launch \(resolvedCommand): \(error)")
            ProcessDiagnostics.log("🔴 [GATE] Releasing after launch failure")
            await gate.release()
            throw error
        }

        await registry.add(spawned)
        let exitObserver = processExitObserverFactory(spawned.pid)
        let terminationCoordinator = OwnedProcessTerminationCoordinator(
            observer: exitObserver,
            processGroupID: spawned.processGroupID
        )
        await onProcessStarted?(spawned.pid)

        let collector = config.logCollector

        return AsyncThrowingStream { continuation in
            ProcessDiagnostics.log("🎬 [STREAM] Stream started for pid=\(spawned.pid)")

            // (A) Start draining output immediately (prevents cross‑pipe back‑pressure)
            let group = DispatchGroup()
            let stdoutTailLimit = config.captureStdoutTailBytes
            let stderrTailLimit = config.captureStderrTailBytes
            let stdoutTail = OSAllocatedUnfairLock(initialState: Data())
            let stderrTail = OSAllocatedUnfairLock(initialState: Data())

            let gateCoordinator = GateReleaseCoordinator()
            let descriptorCleanup = ProcessDescriptorCleanup(process: spawned)
            let beforeRead = beforeOutputRead

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                beforeRead?()
                let chunkSize = 64 * 1024
                while true {
                    guard let chunk = try? spawned.stdout.read(upToCount: chunkSize), !chunk.isEmpty else { break }
                    stdoutTail.withLock { appendTail(&$0, chunk: chunk, limit: stdoutTailLimit) }
                    if case .terminated = continuation.yield(.stdout(chunk)) {
                        break
                    }
                }
            }

            group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { group.leave() }
                beforeRead?()
                let chunkSize = 64 * 1024
                while true {
                    guard let chunk = try? spawned.stderr.read(upToCount: chunkSize), !chunk.isEmpty else { break }
                    stderrTail.withLock { appendTail(&$0, chunk: chunk, limit: stderrTailLimit) }
                    if case .terminated = continuation.yield(.stderr(chunk)) {
                        break
                    }
                }
            }

            // (B) Feed stdin concurrently, in chunks; close when done
            if let stdin, !stdin.isEmpty,
               let stdinHandle = spawned.stdin,
               let data = stdin.data(using: .utf8)
            {
                if config.logStdinSampleBytes > 0, let collector = config.logCollector,
                   let (sample, truncated) = makeUTF8Sample(from: data, limit: config.logStdinSampleBytes)
                {
                    let suffix = truncated ? "…" : ""
                    collector.appendSection(title: "STDIN (sample)", content: sample + suffix)
                }
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer {
                        descriptorCleanup.closeInput()
                        group.leave()
                    }
                    let chunkSize = 64 * 1024
                    var offset = 0
                    while offset < data.count {
                        let end = min(offset + chunkSize, data.count)
                        let chunk = data.subdata(in: offset ..< end)
                        do { try stdinHandle.write(contentsOf: chunk) }
                        catch { break } // EPIPE or early exit
                        offset = end
                    }
                }
            } else {
                descriptorCleanup.closeInput()
            }

            // This task owns only the stream's bounded terminal result. It never
            // performs registry, descriptor, callback, or gate cleanup.
            let resultTask = Task.detached { () throws -> (Int32, Bool) in
                let outcome: ChildProcessExitObserver.Outcome
                let timedOut: Bool
                if let timeout {
                    if let observedOutcome = await exitObserver.wait(timeout: timeout) {
                        outcome = observedOutcome
                        timedOut = false
                    } else {
                        timedOut = true
                        ProcessDiagnostics.log("Process timed out after \(timeout) seconds; terminating")
                        await terminationCoordinator.terminate { message in
                            ProcessDiagnostics.log(message)
                        }
                        guard let settledOutcome = await exitObserver.wait(timeout: 0) else {
                            throw Self.unresolvedOwnedProcessError(pid: spawned.pid)
                        }
                        outcome = settledOutcome
                    }
                } else {
                    guard let observedOutcome = await exitObserver.wait() else {
                        throw Self.unresolvedOwnedProcessError(pid: spawned.pid)
                    }
                    outcome = observedOutcome
                    timedOut = false
                }
                return try Self.streamTerminationResult(from: outcome, timedOut: timedOut)
            }

            // This is the sole physical finalizer. It may remain pending after a
            // bounded stream failure, retaining observer/registry/gate ownership
            // until the existing observer reports a terminal outcome.
            let finalizationTask = Task.detached { [self, gateCoordinator] () -> Bool in
                guard let outcome = await exitObserver.wait() else {
                    ProcessDiagnostics.log(Self.unresolvedOwnedProcessError(pid: spawned.pid).localizedDescription)
                    return false
                }

                if case let .failed(error) = outcome {
                    ProcessDiagnostics.log("❌ [REAPER] Observation failed for pid=\(spawned.pid): \(error)")
                }
                await ProcessTermination.terminateProcessGroupAfterRootReap(
                    processGroupID: spawned.processGroupID,
                    logger: { message in
                        ProcessDiagnostics.log(message)
                    }
                )
                // Reaping the child does not mean its queued readers have consumed
                // the pipe buffers. Keep output open until they reach EOF.
                descriptorCleanup.closeInput()
                beforeOutputDrain?()
                let groupFinished = await Self.waitForGroup(group, timeout: outputDrainTimeout)
                if !groupFinished {
                    // Publish a bounded failure, but retain physical ownership until
                    // readers settle. Do not inspect their tails or release the gate early.
                    continuation.finish(throwing: CLIProcessRunnerError.waitFailed(
                        "Output readers for owned process \(spawned.pid) did not drain before deadline"
                    ))
                    descriptorCleanup.closeOutput()
                    await Self.waitForGroup(group)
                }
                descriptorCleanup.closeAll()

                let stdoutTailSnapshot = stdoutTail.withLock { $0 }
                if !stdoutTailSnapshot.isEmpty {
                    collector?.appendDataSection(title: "STDOUT", data: stdoutTailSnapshot)
                }
                let stderrTailSnapshot = stderrTail.withLock { $0 }
                if !stderrTailSnapshot.isEmpty {
                    collector?.appendDataSection(title: "STDERR", data: stderrTailSnapshot)
                }

                ProcessDiagnostics.log("🧹 [CLEANUP] Cleaning up pid=\(spawned.pid)")
                if await cleanupProcess(pid: spawned.pid, descriptorCleanup: descriptorCleanup) {
                    await onProcessTerminated?(spawned.pid)
                }
                ProcessDiagnostics.log("🔴 [GATE] Releasing gate for pid=\(spawned.pid)")
                if await gateCoordinator.markReleased() {
                    await gate.release()
                    ProcessDiagnostics.log("🎉 [GATE] Released for pid=\(spawned.pid)")
                } else {
                    ProcessDiagnostics.log("⚠️ [GATE] Double-release prevented for pid=\(spawned.pid)")
                }
                return groupFinished
            }

            // Stream publication is separate from physical finalization so a
            // bounded timeout/failure is observable without returning admission
            // capacity while the observer still owns the child.
            Task.detached { [self] in
                do {
                    let (status, timedOut) = try await resultTask.value
                    // A successful terminal result is published only after the sole
                    // finalizer has closed descriptors and drained the reader group.
                    // If resultTask throws an unresolved-owner failure, this await is
                    // skipped so the bounded failure remains observable immediately.
                    guard await finalizationTask.value else { return }
                    if status == 0, !timedOut, resolvedCommand.contains("/"),
                       Self.isRunnableExecutable(resolvedCommand)
                    {
                        await ResolvedCommandCache.shared.put(resolvedCommand, for: config.command)
                    }
                    continuation.yield(.terminated(status: status, timedOut: timedOut))
                    continuation.finish()
                    ProcessDiagnostics.log("✅ [STREAM] Finished normally for pid=\(spawned.pid)")
                } catch {
                    ProcessDiagnostics.log("❌ [ERROR] Wait failed for pid=\(spawned.pid): \(error)")
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { [spawned, exitObserver, terminationCoordinator, finalizationTask] reason in
                guard case .cancelled = reason else {
                    // Normal finish: the observer-driven finalizer owns descriptor,
                    // registry, callback, and gate cleanup.
                    return
                }

                ProcessDiagnostics.log("🛑 [CANCEL] Cancelled pid=\(spawned.pid)")
                // Cancellation requests bounded TERM→KILL cleanup through the same
                // observer owner. The finalizer remains responsible for eventual
                // descriptor, registry, lifecycle-callback, and gate cleanup.
                Task.detached {
                    await terminationCoordinator.terminate { message in
                        ProcessDiagnostics.log(message)
                    }
                    guard await exitObserver.wait(timeout: 0) == nil else {
                        _ = await finalizationTask.value
                        return
                    }
                    let error = Self.unresolvedOwnedProcessError(pid: spawned.pid)
                    ProcessDiagnostics.log("⚠️ [REAPER] \(error.localizedDescription)")
                    continuation.finish(throwing: error)
                }
            }

            // Keep the finalizer alive independently of stream consumption. Its
            // task handle is intentionally captured by the stream closure so the
            // owner remains associated with this child until physical settlement.
            _ = finalizationTask
        }
    }

    package func cancelAll() async {
        // Do not steal cleanup ownership from runStreaming; just request termination.
        let processes = await registry.current()
        for process in processes {
            // The sole cleanup owner closes all descriptors after observing the child.
            ProcessTermination.signalProcessGroupOrPID(
                pid: process.pid,
                processGroupID: process.processGroupID,
                signal: SIGTERM,
                logger: { [weak self] message in self?.log(message) }
            )
        }
        for process in processes {
            // The exit observer remains the sole waitpid owner. Escalate only through the
            // process group so a promptly-exited root cannot leave TERM-ignoring descendants
            // alive or race a second destructive reap.
            guard let processGroupID = process.processGroupID else {
                log("Cannot escalate process \(process.pid) cancellation without a process group")
                continue
            }
            await ProcessTermination.terminateProcessGroup(
                processGroupID: processGroupID,
                logger: { [weak self] message in self?.log(message) }
            )
        }
    }

    private func resolvedEnvironment(
        additionalEnvironment: [String: String] = [:],
        additionalRemovedKeys: Set<String> = [],
        environmentFilter: CLIProcessConfiguration.EnvironmentFilter? = nil
    ) async -> [String: String] {
        var overrides = config.environment
        // Runtime environment variables take highest priority.
        for (key, value) in additionalEnvironment {
            overrides[key] = value
        }
        let result = await ProcessEnvironmentBuilder.build(
            ProcessEnvironmentRequest(
                purpose: .cliRunner,
                overrides: overrides,
                additionalRemovedKeys: additionalRemovedKeys,
                enableDebugLogging: config.enableDebugLogging
            )
        )
        guard let filter = environmentFilter ?? config.environmentFilter else { return result.environment }
        let filtered = await filter(result.environment, additionalEnvironment)
        return ProcessEnvironmentSanitizer.sanitizedForChildLaunch(
            filtered,
            additionalRemovedKeys: additionalRemovedKeys
        )
    }

    private func log(_ message: String) {
        config.logCollector?.append(message)
        if config.enableDebugLogging {
            print("[CLIProcessRunner] \(message)")
        }
    }

    @discardableResult
    private func cleanupProcess(
        pid: pid_t,
        descriptorCleanup: ProcessDescriptorCleanup? = nil
    ) async -> Bool {
        guard let process = await registry.remove(pid: pid) else { return false }
        if let descriptorCleanup {
            descriptorCleanup.closeAll()
        } else {
            process.stdin?.closeFile()
            process.stdout.closeFile()
            process.stderr.closeFile()
        }
        return true
    }

    private func mapLauncherError(
        _ error: ProcessLauncherError,
        command: String,
        workingDirectory: String?
    ) -> CLIProcessRunnerError {
        switch error {
        case let .pipeCreationFailed(label, errnoValue):
            let message = String(cString: strerror(errnoValue))
            return .spawnFailed("Failed to create \(label) pipe for process startup: \(message)")
        case let .descriptorConfigurationFailed(label, fd, underlying):
            let message = String(cString: strerror(underlying.errnoValue))
            return .spawnFailed("Failed to configure \(label) pipe descriptor \(fd) for process startup: \(message)")
        case let .spawnFileActionsFailed(operation, errnoValue):
            let message = String(cString: strerror(errnoValue))
            return .spawnFailed("Failed to configure spawn file actions (\(operation)) for \(command): \(message)")
        case let .changeDirectoryFailed(path, errnoValue):
            let message = String(cString: strerror(errnoValue))
            return .spawnFailed("Unable to set working directory to \(path): \(message)")
        case let .spawnAttributesFailed(operation, errnoValue):
            let message = String(cString: strerror(errnoValue))
            if let workingDirectory {
                return .spawnFailed("Failed to configure spawn attributes (\(operation)) for \(command) in \(workingDirectory): \(message)")
            }
            return .spawnFailed("Failed to configure spawn attributes (\(operation)) for \(command): \(message)")
        case let .spawnFailed(errnoValue):
            if errnoValue == ENOENT {
                return .commandNotFound(command)
            }
            let message = String(cString: strerror(errnoValue))
            if let workingDirectory {
                return .spawnFailed("Failed to launch \(command) in \(workingDirectory): \(message)")
            }
            return .spawnFailed("Failed to launch \(command): \(message)")
        }
    }

    // MARK: - Async helpers

    /// Async wrapper around DispatchGroup.wait() to avoid blocking in async contexts
    private static func waitForGroup(_ group: DispatchGroup) async {
        await withCheckedContinuation { continuation in
            group.notify(queue: .global()) {
                continuation.resume()
            }
        }
    }

    /// Race drain completion against a deadline without a task-group scope that
    /// waits for the losing (uncancellable) group notification before returning.
    private static func waitForGroup(_ group: DispatchGroup, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            let completion = ProcessDrainCompletion(continuation)
            group.notify(queue: .global()) { completion.finish(true) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                completion.finish(false)
            }
        }
    }

    // MARK: - Cooperative process termination (no blocking sleeps)

    private static func unresolvedOwnedProcessError(pid: pid_t) -> CLIProcessRunnerError {
        .waitFailed(
            "Owned process \(pid) did not settle after bounded termination; "
                + "the exit observer remains responsible for cleanup"
        )
    }

    private static func streamTerminationResult(
        from outcome: ChildProcessExitObserver.Outcome,
        timedOut: Bool
    ) throws -> (Int32, Bool) {
        switch outcome {
        case let .exited(status):
            return (status.normalizedExitCode, timedOut)
        case let .failed(error):
            throw mapTerminationError(error)
        }
    }

    private static func mapTerminationError(_ error: ProcessTerminationError) -> CLIProcessRunnerError {
        switch error {
        case let .childOwnershipLost(pid):
            .waitFailed("waitpid reported ECHILD for sole-reaper child \(pid)")
        case let .waitFailed(message):
            .waitFailed(message)
        }
    }

    private static func waitForTerminationAsync(
        pid: pid_t,
        processGroupID: pid_t?,
        timeout: TimeInterval?,
        timeoutCleanupPolicy: ProcessTermination.TimeoutCleanupPolicy? = nil,
        logger: (String) -> Void
    ) async throws -> (Int32, Bool) {
        do {
            let (exitCode, timedOut) = try await ProcessTermination.waitForTermination(
                pid: pid,
                processGroupID: processGroupID,
                timeout: timeout,
                timeoutCleanupPolicy: timeoutCleanupPolicy,
                logger: logger
            )
            return (exitCode, timedOut)
        } catch let terminationError as ProcessTerminationError {
            throw mapTerminationError(terminationError)
        }
    }
}
