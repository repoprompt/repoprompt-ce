import Darwin
import Foundation
import os
import RepoPromptFoundation

package actor CLIEnvironmentCache {
    package static let shared = CLIEnvironmentCache()

    private var cachedSnapshots: [ShellEnvironmentCaptureMode: CLIEnvironmentSnapshot] = [:]
    private var fallbackEnvironments: [ShellEnvironmentCaptureMode: [String: String]] = [:]
    private var loadTasks: [ShellEnvironmentCaptureMode: Task<CLIEnvironmentSnapshot, Never>] = [:]
    private var loadGenerations: [ShellEnvironmentCaptureMode: UInt64] = [:]

    package func invalidate() {
        for mode in ShellEnvironmentCaptureMode.allCases {
            loadGenerations[mode, default: 0] &+= 1
            loadTasks[mode]?.cancel()
            loadTasks[mode] = nil
            if let cachedSnapshot = cachedSnapshots[mode] {
                fallbackEnvironments[mode] = cachedSnapshot.environment
            }
            cachedSnapshots[mode] = nil
        }
    }

    package func environment(enableLogging: Bool) async -> [String: String] {
        await environmentSnapshot(enableLogging: enableLogging).environment
    }

    package func environmentSnapshot(
        enableLogging: Bool,
        forceRefresh: Bool = false,
        captureMode: ShellEnvironmentCaptureMode = .interactiveLoginShell
    ) async -> CLIEnvironmentSnapshot {
        if forceRefresh {
            invalidate(captureMode: captureMode)
        }

        // Return cached result if available.
        if let cachedSnapshot = cachedSnapshots[captureMode] {
            return cachedSnapshot
        }

        // If a load is already in progress for this mode, wait for it.
        if let existingTask = loadTasks[captureMode] {
            return await existingTask.value
        }

        // Start a new load task for this capture mode. Interactive and non-interactive
        // login shells are cached separately so fast Codex app-server launches do not
        // downgrade providers that explicitly need interactive shell initialization.
        let previousEnvironment = fallbackEnvironments[captureMode]
        loadGenerations[captureMode, default: 0] &+= 1
        let generation = loadGenerations[captureMode, default: 0]
        let task = Task<CLIEnvironmentSnapshot, Never> {
            await Self.loadLoginShellEnvironment(
                enableLogging: enableLogging,
                previousEnvironment: previousEnvironment,
                captureMode: captureMode
            )
        }
        loadTasks[captureMode] = task
        let snapshot = await task.value
        if loadGenerations[captureMode, default: 0] == generation {
            cachedSnapshots[captureMode] = snapshot
            fallbackEnvironments[captureMode] = snapshot.environment
            loadTasks[captureMode] = nil
        }
        return snapshot
    }

    private func invalidate(captureMode: ShellEnvironmentCaptureMode) {
        loadGenerations[captureMode, default: 0] &+= 1
        loadTasks[captureMode]?.cancel()
        loadTasks[captureMode] = nil
        if let cachedSnapshot = cachedSnapshots[captureMode] {
            fallbackEnvironments[captureMode] = cachedSnapshot.environment
        }
        cachedSnapshots[captureMode] = nil
    }

    private static func log(_ message: @autoclosure () -> String, enabled: Bool) {
        ProcessDebugLogging.log(prefix: "CLIEnvironmentCache", message(), enabled: enabled)
    }

    private static let subprocessControlQueue = DispatchQueue(
        label: "RepoPromptProcess.CLIEnvironmentCache.control",
        qos: .utility,
        attributes: .concurrent
    )

    fileprivate final class CancellableDispatchTimer: @unchecked Sendable {
        private let timer: DispatchSourceTimer
        private let isCancelled = OSAllocatedUnfairLock(initialState: false)

        init(queue: DispatchQueue, deadline: DispatchTime, handler: @escaping @Sendable () -> Void) {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.timer = timer
            timer.schedule(deadline: deadline, leeway: .milliseconds(10))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let shouldRun = isCancelled.withLock { cancelled -> Bool in
                    guard !cancelled else { return false }
                    cancelled = true
                    return true
                }
                self.timer.cancel()
                if shouldRun {
                    handler()
                }
            }
            timer.resume()
        }

        func cancel() {
            let shouldCancel = isCancelled.withLock { cancelled -> Bool in
                guard !cancelled else { return false }
                cancelled = true
                return true
            }
            if shouldCancel {
                timer.cancel()
            }
        }
    }

    private enum SubprocessWaitOutcome: Sendable {
        case exited
        case timedOut
        case cancelled
    }

    private struct SubprocessWaitState: Sendable {
        var isProcessExited = false
        var isCompleted = false
        var isTimedOut = false
        var isCancelled = false
        var continuation: CheckedContinuation<SubprocessWaitOutcome, Never>?
        var timeoutTimer: CancellableDispatchTimer?
        var killTimer: CancellableDispatchTimer?
    }

    private static func loadLoginShellEnvironment(
        enableLogging: Bool,
        previousEnvironment: [String: String]?,
        captureMode: ShellEnvironmentCaptureMode
    ) async -> CLIEnvironmentSnapshot {
        // Native app launches can inherit a minimal launchd PATH, while terminal launches
        // usually inherit a fully initialized shell PATH. Capture the user's login shell
        // when possible and then enrich with shared native defaults so providers do not
        // each carry stale package-manager or version-manager path guesses.
        let baseEnv = ProcessInfo.processInfo.environment
        func fallbackEnv(_ reason: String) async -> CLIEnvironmentSnapshot {
            let source = previousEnvironment == nil ? "base environment" : "last successful environment"
            log("\(reason); falling back to \(source)", enabled: enableLogging)
            if let previousEnvironment {
                return CLIEnvironmentSnapshot(
                    environment: previousEnvironment,
                    source: .previousCapturedFallback
                )
            }
            return CLIEnvironmentSnapshot(
                environment: await buildFinalEnvironment(captured: [:], baseEnv: baseEnv, enableLogging: enableLogging),
                source: .enrichedFallback
            )
        }
        guard let shell = userLoginShell() else {
            return await fallbackEnv("Unable to determine user login shell")
        }
        log("Launching login shell \(shell) to capture environment mode=\(captureMode)", enabled: enableLogging)
        let seededEnv = composeShellCommandEnvironment(from: baseEnv, shell: shell)
        let primaryArguments: [String] = switch captureMode {
        case .interactiveLoginShell:
            ["-l", "-i", "-c", "env"]
        case .loginShell:
            ["-l", "-c", "env"]
        }
        guard var captured = await captureEnvironment(
            shell: shell,
            arguments: primaryArguments,
            environment: seededEnv,
            enableLogging: enableLogging,
            timeout: loginShellCaptureTimeout
        ) else {
            return await fallbackEnv("Login shell capture failed or timed out")
        }
        if captureMode == .interactiveLoginShell,
           pathLooksInsufficient(captured["PATH"])
        {
            log("Captured PATH is minimal; retrying without interactive flag", enabled: enableLogging)
            if let retry = await captureEnvironment(
                shell: shell,
                arguments: ["-l", "-c", "env"],
                environment: seededEnv,
                enableLogging: enableLogging,
                timeout: loginShellCaptureTimeout
            ) {
                captured = mergeEnvironments(primary: retry, fallback: captured)
            }
        }
        return CLIEnvironmentSnapshot(
            environment: await buildFinalEnvironment(captured: captured, baseEnv: baseEnv, enableLogging: enableLogging),
            source: .capturedLoginShell
        )
    }

    private static func captureEnvironment(
        shell: String,
        arguments: [String],
        environment: [String: String],
        enableLogging: Bool,
        timeout: TimeInterval,
        beforeStdoutRead: (@Sendable () -> Void)? = nil,
        beforeStderrRead: (@Sendable () -> Void)? = nil,
        beforeDrain: (@Sendable () -> Void)? = nil,
        onProcessStarted: (@Sendable () -> Void)? = nil,
        onPipeClosed: (@Sendable () -> Void)? = nil
    ) async -> [String: String]? {
        guard !Task.isCancelled else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.environment = environment
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let stdoutCapture = ShellOutputCapture(
            fileHandle: stdoutPipe.fileHandleForReading,
            beforeRead: beforeStdoutRead,
            onClosed: onPipeClosed
        )
        let stderrCapture = ShellOutputCapture(
            fileHandle: stderrPipe.fileHandleForReading,
            beforeRead: beforeStderrRead,
            onClosed: onPipeClosed
        )
        defer {
            stdoutCapture.stop()
            stderrCapture.stop()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
        }

        // Wait on process exit asynchronously via terminationHandler + deadline timers so
        // Swift's cooperative concurrency thread pool is never blocked by a slow login shell.
        let waitState = OSAllocatedUnfairLock(initialState: SubprocessWaitState())
        let finishWait: @Sendable (SubprocessWaitOutcome) -> Void = { outcome in
            let continuation: CheckedContinuation<SubprocessWaitOutcome, Never>? = waitState.withLock { state in
                guard !state.isCompleted else { return nil }
                state.isCompleted = true
                state.timeoutTimer?.cancel()
                state.timeoutTimer = nil
                if state.isProcessExited {
                    state.killTimer?.cancel()
                    state.killTimer = nil
                }
                let cont = state.continuation
                state.continuation = nil
                return cont
            }
            continuation?.resume(returning: outcome)
        }

        let escalateTermination: @Sendable (SubprocessWaitOutcome) -> Void = { outcome in
            let shouldTerminate: Bool = waitState.withLock { state in
                guard !state.isProcessExited else { return false }
                if outcome == .timedOut {
                    guard !state.isTimedOut, !state.isCancelled else { return false }
                    state.isTimedOut = true
                } else if outcome == .cancelled {
                    guard !state.isCancelled else { return false }
                    state.isCancelled = true
                }
                state.timeoutTimer?.cancel()
                state.timeoutTimer = nil
                return true
            }
            guard shouldTerminate else { return }
            if outcome == .timedOut {
                log("Login shell capture timed out after \(timeout)s; terminating process", enabled: enableLogging)
            }
            if process.isRunning {
                process.terminate()
            }
            let pid = process.processIdentifier
            let killTimer = CancellableDispatchTimer(
                queue: subprocessControlQueue,
                deadline: .now() + loginShellTerminationGraceInterval
            ) {
                let needsKill = waitState.withLock { state -> Bool in
                    !state.isProcessExited
                }
                if needsKill, process.isRunning {
                    log("Login shell did not exit after SIGTERM; sending SIGKILL", enabled: enableLogging)
                    kill(pid, SIGKILL)
                }
                finishWait(outcome)
            }
            let kept = waitState.withLock { state -> Bool in
                guard !state.isProcessExited else { return false }
                state.killTimer?.cancel()
                state.killTimer = killTimer
                return true
            }
            if !kept {
                killTimer.cancel()
            }
            // On explicit cancellation, return promptly after sending SIGTERM while keeping
            // the grace SIGKILL timer armed until terminationHandler observes process exit.
            if outcome == .cancelled {
                finishWait(.cancelled)
            }
        }

        process.terminationHandler = { _ in
            let outcome = waitState.withLock { state -> SubprocessWaitOutcome in
                state.isProcessExited = true
                state.timeoutTimer?.cancel()
                state.timeoutTimer = nil
                state.killTimer?.cancel()
                state.killTimer = nil
                if state.isCancelled { return .cancelled }
                if state.isTimedOut { return .timedOut }
                return .exited
            }
            finishWait(outcome)
        }

        let captureDeadline = DispatchTime.now() + timeout
        do {
            log("Running: \(shell) \(arguments.joined(separator: " "))", enabled: enableLogging)
            try process.run()
            onProcessStarted?()
        } catch {
            process.terminationHandler = nil
            log("Failed to run login shell: \(error)", enabled: enableLogging)
            return nil
        }

        let waitOutcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<SubprocessWaitOutcome, Never>) in
                let timeoutTimer = CancellableDispatchTimer(
                    queue: subprocessControlQueue,
                    deadline: captureDeadline
                ) {
                    escalateTermination(.timedOut)
                }
                let immediateOutcome: SubprocessWaitOutcome? = waitState.withLock { state in
                    if state.isCompleted {
                        return state.isCancelled ? .cancelled : (state.isTimedOut ? .timedOut : .exited)
                    }
                    if state.isProcessExited {
                        state.isCompleted = true
                        return state.isCancelled ? .cancelled : (state.isTimedOut ? .timedOut : .exited)
                    }
                    if state.isCancelled {
                        state.isCompleted = true
                        return .cancelled
                    }
                    state.continuation = continuation
                    state.timeoutTimer = timeoutTimer
                    return nil
                }
                if let immediateOutcome {
                    timeoutTimer.cancel()
                    continuation.resume(returning: immediateOutcome)
                }
            }
        } onCancel: {
            escalateTermination(.cancelled)
        }

        guard waitOutcome == .exited, !Task.isCancelled else {
            return nil
        }

        // A child can exit while either reader still has buffered bytes. Parse only
        // after both drains finish, under the same deadline as the shell itself.
        // DispatchIO can stop a drain if a shell descendant keeps its writer open.
        if let beforeDrain {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                subprocessControlQueue.async {
                    beforeDrain()
                    continuation.resume()
                }
            }
        }
        guard !Task.isCancelled,
              let stdoutAccum = await stdoutCapture.drainedDataAsync(deadline: captureDeadline),
              let stderrAccum = await stderrCapture.drainedDataAsync(deadline: captureDeadline),
              !Task.isCancelled
        else {
            log("Login shell output did not finish before the capture deadline", enabled: enableLogging)
            return nil
        }
        log("Login shell exit status: \(process.terminationStatus)", enabled: enableLogging)
        if !stderrAccum.isEmpty, let errStr = String(data: stderrAccum, encoding: .utf8) {
            log("STDERR from login shell:\n\(errStr)", enabled: enableLogging)
        }
        guard process.terminationStatus == 0 else { return nil }
        var env: [String: String] = [:]
        if let output = String(data: stdoutAccum, encoding: .utf8) {
            for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let idx = line.firstIndex(of: "=") else { continue }
                let key = String(line[..<idx])
                let value = String(line[line.index(after: idx)...])
                env[key] = value
            }
        }
        log("Captured \(env.count) environment variables", enabled: enableLogging)
        return env
    }

    private static func buildFinalEnvironment(
        captured: [String: String],
        baseEnv: [String: String],
        enableLogging: Bool
    ) async -> [String: String] {
        var finalEnv = mergeEnvironments(primary: captured, fallback: baseEnv)
        let home = finalEnv["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        finalEnv["HOME"] = home
        let fallbackPath: String
        if let existing = finalEnv["PATH"], !existing.isEmpty {
            fallbackPath = existing
        } else {
            fallbackPath = await defaultSystemPathAsync() ?? fallbackSystemPath
        }
        let enriched = enrichedPath(existing: fallbackPath, home: home, enableLogging: enableLogging)
        finalEnv["PATH"] = enriched
        return finalEnv
    }

    private static func defaultSystemPathAsync() async -> String? {
        await withCheckedContinuation { continuation in
            subprocessControlQueue.async {
                continuation.resume(returning: defaultSystemPath())
            }
        }
    }

    private static func mergeEnvironments(primary: [String: String], fallback: [String: String]) -> [String: String] {
        var merged = fallback
        for (key, value) in primary where !value.isEmpty {
            merged[key] = value
        }
        return merged
    }

    private static func pathLooksInsufficient(_ pathValue: String?) -> Bool {
        guard let pathValue, !pathValue.isEmpty else { return true }
        let components = pathValue.split(separator: ":").map(String.init)
        let nonSystem = components.filter { !standardSystemPaths.contains($0) }
        return nonSystem.isEmpty
    }

    private static func enrichedPath(existing: String?, home: String?, enableLogging: Bool) -> String {
        var components: [String] = []
        var seen = Set<String>()
        func appendComponent(_ value: String) {
            guard !value.isEmpty else { return }
            if seen.insert(value).inserted {
                components.append(value)
            }
        }
        let basePath = (existing?.isEmpty == false ? existing : (defaultSystemPath() ?? fallbackSystemPath)) ?? fallbackSystemPath
        for part in basePath.split(separator: ":") {
            appendComponent(String(part))
        }
        var appendedFallback = false
        for candidate in fallbackPathCandidates {
            let expanded = expandTilde(candidate, home: home)
            guard !expanded.isEmpty else { continue }
            if !FileManager.default.fileExists(atPath: expanded) { continue }
            if !seen.contains(expanded) {
                appendComponent(expanded)
                appendedFallback = true
            }
        }
        log("Added fallback PATH entries", enabled: enableLogging && appendedFallback)
        return components.joined(separator: ":")
    }

    private static func defaultSystemPath() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/path_helper")
        process.arguments = ["-s"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = try? pipe.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let data else { return nil }
        guard let output = String(data: data, encoding: .utf8) else { return nil }
        if let range = output.range(of: "PATH=\"") {
            let substring = output[range.upperBound...]
            if let endQuote = substring.firstIndex(of: "\"") {
                return String(substring[..<endQuote])
            }
        }
        return nil
    }

    private static func expandTilde(_ path: String, home: String?) -> String {
        guard path.contains("~") else { return path }
        if let home, path.hasPrefix("~") {
            let suffix = path.dropFirst()
            return home + suffix
        }
        return (path as NSString).expandingTildeInPath
    }

    private static let loginShellCaptureTimeout: TimeInterval = 5
    private static let loginShellTerminationGraceInterval: TimeInterval = 2
    private static let fallbackSystemPath = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    private static let standardSystemPaths: Set<String> = [
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin"
    ]
    private static let fallbackPathCandidates: [String] = CLINativePathDefaults.loginShellFallbackCandidates

    #if DEBUG
        @_spi(TestSupport)
        public static func capturedEnvironment(enableLogging: Bool) async -> [String: String] {
            await shared.environment(enableLogging: enableLogging)
        }

        static func test_snapshot(environment: [String: String], source: ShellEnvironmentSource) -> CLIEnvironmentSnapshot {
            CLIEnvironmentSnapshot(environment: environment, source: source)
        }

        static func test_enrichedPath(existing: String?, home: String?) -> String {
            enrichedPath(existing: existing, home: home, enableLogging: false)
        }

        static func test_pathLooksInsufficient(_ value: String?) -> Bool {
            pathLooksInsufficient(value)
        }

        static func test_captureEnvironment(
            shell: String = "/bin/sh",
            arguments: [String],
            environment: [String: String] = [:],
            timeout: TimeInterval = 5,
            beforeStdoutRead: (@Sendable () -> Void)? = nil,
            beforeStderrRead: (@Sendable () -> Void)? = nil,
            beforeDrain: (@Sendable () -> Void)? = nil,
            onProcessStarted: (@Sendable () -> Void)? = nil,
            onPipeClosed: (@Sendable () -> Void)? = nil
        ) async -> [String: String]? {
            await captureEnvironment(
                shell: shell,
                arguments: arguments,
                environment: environment,
                enableLogging: false,
                timeout: timeout,
                beforeStdoutRead: beforeStdoutRead,
                beforeStderrRead: beforeStderrRead,
                beforeDrain: beforeDrain,
                onProcessStarted: onProcessStarted,
                onPipeClosed: onPipeClosed
            )
        }
    #endif

    private static func composeShellCommandEnvironment(from env: [String: String], shell: String) -> [String: String] {
        var composed = env
        func ensure(_ key: String, value: String) {
            if composed[key]?.isEmpty ?? true {
                composed[key] = value
            }
        }
        ensure("SHELL", value: shell)
        composed["TERM"] = "xterm-256color"
        ensure("TERM_PROGRAM", value: "Apple_Terminal")
        ensure("TERM_PROGRAM_VERSION", value: "1.0")
        ensure("LANG", value: "en_US.UTF-8")
        ensure("LC_CTYPE", value: "en_US.UTF-8")
        ensure("HOME", value: NSHomeDirectory())
        ensure("USER", value: NSUserName())
        if composed["MISE_ACTIVATE_SHELL"] == nil {
            composed["MISE_ACTIVATE_SHELL"] = "1"
        }
        if composed["INTELLIJ_ENVIRONMENT_READER"] == nil {
            composed["INTELLIJ_ENVIRONMENT_READER"] = "1"
        }
        composed["RP_SHELL_LOOKUP"] = "1"
        return composed
    }

    private static func userLoginShell() -> String? {
        guard let passwdPointer = getpwuid(getuid()), let shellPointer = passwdPointer.pointee.pw_shell else { return nil }
        return String(cString: shellPointer)
    }
}

/// Owns a pipe until DispatchIO relinquishes it, including when a descendant
/// retains the write end after the login shell exits. Buffer access stays on one
/// serial queue; a completed drain is the only path that exposes its contents.
final class ShellOutputCapture: @unchecked Sendable {
    private let channel: DispatchIO
    private let queue = DispatchQueue(label: "RepoPromptProcess.loginShellOutput", qos: .userInitiated)
    private let completion = DispatchGroup()
    private var data = Data()
    private var readError: Int32 = 0

    init(
        fileHandle: FileHandle,
        beforeRead: (@Sendable () -> Void)? = nil,
        onReadSubmitted: (@Sendable () -> Void)? = nil,
        onClosed: (@Sendable () -> Void)? = nil
    ) {
        channel = DispatchIO(type: .stream, fileDescriptor: fileHandle.fileDescriptor, queue: queue) { _ in
            try? fileHandle.close()
            onClosed?()
        }
        completion.enter()
        queue.async { [self] in
            beforeRead?()
            channel.read(offset: 0, length: Int.max, queue: queue) { [self] done, chunk, error in
                if let chunk {
                    data.append(contentsOf: chunk)
                }
                if error != 0 {
                    readError = error
                }
                if done {
                    completion.leave()
                }
            }
            onReadSubmitted?()
        }
    }

    func drainedData(deadline: DispatchTime) -> Data? {
        guard completion.wait(timeout: deadline) == .success else { return nil }
        return queue.sync { readError == 0 ? data : nil }
    }

    private struct AsyncDrainState: Sendable {
        var resumed = false
        var continuation: CheckedContinuation<Data?, Never>?
        var timeout: CLIEnvironmentCache.CancellableDispatchTimer?
    }

    /// Awaits pipe drain completion without blocking a Swift cooperative thread.
    func drainedDataAsync(deadline: DispatchTime) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let state = OSAllocatedUnfairLock(initialState: AsyncDrainState())
        let finish: @Sendable (Data?) -> Void = { result in
            let continuation = state.withLock { state -> CheckedContinuation<Data?, Never>? in
                guard !state.resumed else { return nil }
                state.resumed = true
                state.timeout?.cancel()
                state.timeout = nil
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume(returning: result)
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // The source must already be active if cancellation wins before installation.
                let timer = CLIEnvironmentCache.CancellableDispatchTimer(queue: .global(qos: .utility), deadline: deadline) {
                    finish(nil)
                }
                let installed = state.withLock { state in
                    guard !state.resumed else { return false }
                    state.continuation = continuation
                    state.timeout = timer
                    return true
                }
                guard installed else {
                    timer.cancel()
                    continuation.resume(returning: nil)
                    return
                }
                completion.notify(queue: queue) { [self] in
                    let result: Data? = readError == 0 ? data : nil
                    finish(result)
                }
            }
        } onCancel: {
            finish(nil)
        }
    }

    func stop() {
        channel.close(flags: .stop)
    }
}
