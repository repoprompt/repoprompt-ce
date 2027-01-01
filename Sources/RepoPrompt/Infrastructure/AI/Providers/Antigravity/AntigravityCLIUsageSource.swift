import Foundation
import RepoPromptProcess
import RepoPromptProviderQuota

/// Only the installed CLI owns this sign-in. Managed ACP profiles may use another account.
enum AntigravityCLIUsageSource {
    /// True when Agent Mode launches the same installed `agy` binary and global CLI sign-in
    /// that `agy usage --json` reads (i.e. no legacy managed ACP server bundle overrides it).
    static func sharesRuntimeWithAgentMode(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        AntigravityRuntimeManager.installedRuntimeSync() == nil
            && AntigravityCLILocator.installedCommand(environment: environment) != nil
    }

    static func read(
        _ context: ProviderQuotaReadContext,
        allowAdvisoryRead: Bool = false
    ) async throws -> ProviderQuotaSnapshot {
        if context.isAdvisory, !allowAdvisoryRead {
            throw ProviderQuotaReadError.needsConsent
        }
        try ProviderProcessLaunchPolicy.check()
        try Task.checkCancellation()
        // A login shell may put a different agy first. Always prefer the launcher
        // Agent Mode actually uses, including for display readings later seen by routing.
        let command: String
        let routable: Bool
        if let installed = AntigravityCLILocator.installedCommand() {
            command = installed
            routable = true
        } else {
            guard !context.isAdvisory else { throw ProviderQuotaReadError.antigravityCLIUnavailable }
            let environment = await CLIEnvironmentCache.shared.environment(enableLogging: false)
            guard let fallback = AntigravityCLILocator.installedCommand(environment: environment) else {
                throw ProviderQuotaReadError.antigravityCLIUnavailable
            }
            command = fallback
            routable = false
        }
        return try await read(using: CLIProcessConfiguration(
            command: command, shellLookupMode: .disabled, captureStderrTailBytes: 0
        ), routable: routable)
    }

    static func read(using configuration: CLIProcessConfiguration, routable: Bool = true) async throws -> ProviderQuotaSnapshot {
        do {
            let identity = try ExecutableFileIdentity.captureForTrustedPathLaunch(atPath: configuration.command)
            var config = configuration
            config.command = identity.canonicalPath
            // Older CLIs may treat an unknown positional argument as a prompt.
            let help = try await run(config, args: ["--help"], timeout: 5)
            guard AntigravityCLIUsageRecord.advertisesUsage(in: help.stdout) ||
                AntigravityCLIUsageRecord.advertisesUsage(in: help.stderr)
            else { throw ProviderQuotaReadError.antigravityUsageUnsupported }

            try identity.validateForTrustedPathLaunch(atPath: identity.canonicalPath)
            let result = try await run(config, args: ["--log-file", "/dev/null", "usage", "--json"], timeout: 30)
            guard let snapshot = AntigravityCLIUsageRecord.snapshot(from: result.stdout, routable: routable) else {
                throw ProviderQuotaReadError.antigravityUsageNotReported
            }
            return snapshot
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ProviderQuotaReadError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw launchFailure(for: error)
        }
    }

    static func launchFailure(for error: any Error) -> ProviderQuotaReadError {
        switch error {
        case CLIProcessRunnerError.commandNotFound: .antigravityCLIUnavailable
        case CLIProcessRunnerError.waitFailed: .antigravityUsageNotReported
        default:
            // Runner errors can include executable and working directory paths.
            .antigravityCLILaunchFailed(reason: AntigravityLaunchDiagnostic.message(for: error) ?? "Could not start Antigravity.")
        }
    }

    private static func run(_ configuration: CLIProcessConfiguration, args: [String], timeout: TimeInterval) async throws -> (stdout: Data, stderr: Data) {
        try Task.checkCancellation()
        // Each command gets a clean directory. Keep it until the process is reaped,
        // even when the reader leaves early on cancellation or excess output.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RPCE-AgyUsage-\(UUID().uuidString)", isDirectory: true)
        do {
            try CLIUsagePrivateFiles.createDirectory(root)
        } catch {
            throw launchFailure(for: error)
        }
        var config = configuration
        config.workingDirectory = root.path
        let runner = CLIProcessRunner(config: config)
        let events: AsyncThrowingStream<CLIProcessRunner.StreamEvent, Error>
        do {
            events = try await runner.runStreaming(
                args: args, stdin: nil, outputMode: .none, timeout: timeout,
                onProcessTerminated: { _ in try? FileManager.default.removeItem(at: root) }
            )
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        var stdout = Data()
        var stderr = Data()
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case let .stdout(chunk): stdout.append(chunk)
            case let .stderr(chunk): stderr.append(chunk)
            case let .terminated(status, timedOut):
                guard !timedOut else { throw ProviderQuotaReadError.antigravityUsageNotReported }
                guard status == 0 else {
                    if String(decoding: stderr, as: UTF8.self).localizedCaseInsensitiveContains("please sign in") {
                        throw ProviderQuotaReadError.signInRequired
                    }
                    throw ProviderQuotaReadError.antigravityUsageNotReported
                }
                return (stdout, stderr)
            }
            guard stdout.count + stderr.count <= AntigravityCLIUsageRecord.maximumBytes else {
                throw ProviderQuotaReadError.antigravityUsageNotReported
            }
        }
        try Task.checkCancellation()
        throw ProviderQuotaReadError.antigravityUsageNotReported
    }
}
