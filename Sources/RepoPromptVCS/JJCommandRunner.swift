import CryptoKit
import Foundation
import RepoPromptProcess

// MARK: - Working-Copy Policy

/// Whether a jj command may snapshot the working copy before it runs.
///
/// jj snapshots by default: every command scans all tracked files and rewrites
/// `.jj/working_copy` state before doing its work. That is required when output must
/// reflect edits nothing has snapshotted yet, and pure overhead otherwise. Callers choose
/// explicitly so that no command silently inherits the expensive default.
public enum JJWorkingCopyPolicy: Sendable, Equatable {
    /// Snapshot the working copy first (jj's default behaviour).
    case snapshot
    /// Read the last recorded snapshot via `--ignore-working-copy`, without scanning or
    /// writing. Only valid for output a snapshot cannot change, or for a read that follows
    /// a snapshot taken earlier in the same operation. Never use it for a command that writes:
    /// jj then neither updates the working copy nor follows a moved git HEAD.
    case recorded
}

// MARK: - JJ Command Runner

/// Actor for executing Jujutsu (jj) commands safely.
/// Uses the same async stream pipe pattern as GitService.runGit for reliable output handling.
public actor JJCommandRunner {
    // MARK: - Types

    public struct JJError: LocalizedError {
        public let message: String
        public var errorDescription: String? {
            message
        }

        public init(_ message: String) {
            self.message = message
        }
    }

    /// Executes a fully assembled jj argument list in place of spawning jj.
    package typealias CommandExecutor = @Sendable (
        _ arguments: [String],
        _ workingDirectory: URL,
        _ stdin: Data?
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32)

    // MARK: - Properties

    /// Test seam; `nil` in production, where commands spawn the real jj executable.
    private let commandExecutor: CommandExecutor?

    /// Resolved path to the jj executable (cached after first resolution).
    private var resolvedExecutablePath: String?

    /// Cached environment for command execution.
    private var cachedEnvironment: [String: String]?

    // MARK: - Initialization

    public init() {
        commandExecutor = nil
    }

    /// Routes every command through `commandExecutor` instead of spawning jj, so jj-backed
    /// behaviour can be tested without a jj installation.
    package init(commandExecutor: @escaping CommandExecutor) {
        self.commandExecutor = commandExecutor
    }

    // MARK: - Public API

    /// Check if jj is available on this system.
    /// - Returns: True if jj executable is found.
    public func isAvailable() async -> Bool {
        if commandExecutor != nil {
            return true
        }
        do {
            _ = try await resolveExecutable()
            return true
        } catch {
            return false
        }
    }

    /// Get the resolved path to the jj executable.
    /// - Returns: The path to jj, or nil if not found.
    public func getExecutablePath() async -> String? {
        try? await resolveExecutable()
    }

    /// Run a jj command and return the output.
    /// - Parameters:
    ///   - args: The arguments to pass to jj (not including the jj command itself).
    ///   - at: The working directory for the command.
    ///   - workingCopy: Whether jj may snapshot the working copy first.
    ///   - stdin: Optional stdin data to send to the process.
    /// - Returns: Tuple of (stdout, stderr, exitCode).
    public func run(
        _ args: [String],
        at repoURL: URL,
        workingCopy: JJWorkingCopyPolicy,
        stdin: Data? = nil
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let arguments = Self.commandArguments(args, workingCopy: workingCopy)
        if let commandExecutor {
            return try await commandExecutor(arguments, repoURL, stdin)
        }

        let executable = try await resolveExecutable()
        let environment = try await getEnvironment()

        return try await runProcess(
            executable: executable,
            args: arguments,
            at: repoURL,
            environment: environment,
            stdin: stdin
        )
    }

    /// Run a jj command and return stdout, throwing on non-zero exit.
    /// - Parameters:
    ///   - args: The arguments to pass to jj.
    ///   - at: The working directory for the command.
    ///   - workingCopy: Whether jj may snapshot the working copy first.
    /// - Returns: The stdout output.
    public func runOrThrow(
        _ args: [String],
        at repoURL: URL,
        workingCopy: JJWorkingCopyPolicy
    ) async throws -> String {
        let (stdout, stderr, exitCode) = try await run(args, at: repoURL, workingCopy: workingCopy)
        guard exitCode == 0 else {
            let command = "jj " + Self.commandArguments(args, workingCopy: workingCopy).joined(separator: " ")
            throw JJError("Command '\(command)' failed with exit code \(exitCode): \(stderr)")
        }
        return stdout
    }

    /// Compute SHA256 hash of data.
    public func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The argument list jj actually receives for `args` under `workingCopy`.
    ///
    /// `--ignore-working-copy` is a global flag, so it goes before the subcommand. Appended
    /// after a trailing `-- <paths>` it would be read as a path and silently change the result.
    package static func commandArguments(_ args: [String], workingCopy: JJWorkingCopyPolicy) -> [String] {
        switch workingCopy {
        case .snapshot:
            args
        case .recorded:
            ["--ignore-working-copy"] + args
        }
    }

    // MARK: - Private Implementation

    /// Resolve the jj executable path using CommandPathResolver.
    private func resolveExecutable() async throws -> String {
        if let cached = resolvedExecutablePath {
            return cached
        }

        // Try to resolve using the command path resolver infrastructure
        let environment = try await getEnvironment()

        // Check common locations in order of preference
        let searchPaths = [
            "/opt/homebrew/bin", // Apple Silicon Homebrew
            "/usr/local/bin", // Intel Homebrew / manual installs
            "/usr/bin", // System
            "~/.cargo/bin" // Cargo install
        ].map { ($0 as NSString).expandingTildeInPath }

        // First, check if it's in PATH
        if let pathEnv = environment["PATH"] {
            let pathDirs = pathEnv.split(separator: ":").map(String.init)
            for dir in pathDirs {
                let candidate = (dir as NSString).appendingPathComponent("jj")
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    resolvedExecutablePath = candidate
                    return candidate
                }
            }
        }

        // Then check common locations
        for dir in searchPaths {
            let candidate = (dir as NSString).appendingPathComponent("jj")
            if FileManager.default.isExecutableFile(atPath: candidate) {
                resolvedExecutablePath = candidate
                return candidate
            }
        }

        throw VCSError.executableNotFound(name: "jj")
    }

    /// Get the environment for command execution.
    private func getEnvironment() async throws -> [String: String] {
        if let cached = cachedEnvironment {
            return cached
        }

        // Start with current environment
        var env = ProcessInfo.processInfo.environment

        // Get login shell environment for proper PATH using the public API
        let shellEnv = await CLIEnvironmentCache.shared.environment(enableLogging: false)
        env.merge(shellEnv) { _, new in new }

        // Ensure no interactive prompts
        env["JJ_TERMINAL_PROMPT"] = "0"

        cachedEnvironment = env
        return env
    }

    /// Run a process with async stream pipe handling.
    /// This mirrors the pattern in GitService.runGit for reliable output collection.
    func runProcess(
        executable: String,
        args: [String],
        at repoURL: URL,
        environment: [String: String],
        stdin: Data?,
        onSpawnedOutputHandles: (@Sendable (FileHandle, FileHandle) -> Void)? = nil
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        try Task.checkCancellation()
        let process = try ProcessLauncher.spawn(
            command: executable, arguments: args, environment: environment,
            workingDirectory: repoURL.path, purpose: .tool
        )
        onSpawnedOutputHandles?(process.stdout, process.stderr)
        var partialOutDrain: GitProcessPipeDrain?
        let stdout: (stream: AsyncStream<Data>, drain: GitProcessPipeDrain)
        let stderr: (stream: AsyncStream<Data>, drain: GitProcessPipeDrain)
        do {
            stdout = try GitProcessPipeDrain.makeStream(readingFrom: process.stdout)
            partialOutDrain = stdout.drain
            stderr = try GitProcessPipeDrain.makeStream(readingFrom: process.stderr)
        } catch {
            partialOutDrain?.cancel()
            try? process.stdin?.close()
            try? process.stdout.close()
            try? process.stderr.close()
            _ = await ProcessTermination.terminateAndReap(pid: process.pid, processGroupID: process.processGroupID)
            throw error
        }

        let outSource = GitProcessPipeDrain.monitor(process.stdout) { stdout.drain.consumeAvailableData() }
        let errSource = GitProcessPipeDrain.monitor(process.stderr) { stderr.drain.consumeAvailableData() }
        let input = process.stdin.map { ProcessInputWriter(fileHandle: $0, data: stdin) }
        async let output = stdout.stream.reduce(into: Data()) { $0.append($1) }
        async let diagnostic = stderr.stream.reduce(into: Data()) { $0.append($1) }
        defer {
            input?.stop()
            outSource.cancel()
            errSource.cancel()
            stdout.drain.cancel()
            stderr.drain.cancel()
        }

        // The sole waiter also terminates the process group on cancellation.
        let result = try await ProcessTermination.waitForTerminationStatus(
            pid: process.pid, processGroupID: process.processGroupID, timeout: nil
        )
        try Task.checkCancellation()
        // Read through EAGAIN after root exit, even if a descendant kept a writer.
        outSource.cancel()
        errSource.cancel()
        stdout.drain.finishReading()
        stderr.drain.finishReading()
        let (outData, errData) = await (output, diagnostic)
        try Task.checkCancellation()
        return (
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? "",
            result.status.terminationStatus
        )
    }
}
