import Foundation
import RepoPromptProcess
import RepoPromptProviderQuota

/// Only the installed CLI owns this sign-in. Managed ACP profiles may use another account.
enum AntigravityCLIUsageSource {
    static func read(_ context: ProviderQuotaReadContext) async throws -> ProviderQuotaSnapshot {
        guard context.userInitiated else { throw ProviderQuotaReadError.needsConsent }
        try ProviderProcessLaunchPolicy.check()
        try Task.checkCancellation()
        let environment = await CLIEnvironmentCache.shared.environment(enableLogging: false)
        guard let command = AntigravityCLILocator.installedCommand(environment: environment) else {
            throw ProviderQuotaReadError.antigravityCLIUnavailable
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RPCE-AgyUsage-\(UUID().uuidString)", isDirectory: true)
        try CLIUsagePrivateFiles.createDirectory(root)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let identity = try ExecutableFileIdentity.captureForTrustedPathLaunch(atPath: command)
            let runner = CLIProcessRunner(config: CLIProcessConfiguration(
                command: identity.canonicalPath, workingDirectory: root.path,
                shellLookupMode: .disabled, captureStderrTailBytes: 0
            ))
            return try await read(using: runner, identity: identity)
        } catch CLIProcessRunnerError.commandNotFound {
            throw ProviderQuotaReadError.antigravityCLIUnavailable
        } catch let CLIProcessRunnerError.spawnFailed(message) {
            throw ProviderQuotaReadError.antigravityCLILaunchFailed(reason: message)
        } catch CLIProcessRunnerError.waitFailed {
            throw ProviderQuotaReadError.antigravityUsageNotReported
        } catch let error as ProviderQuotaReadError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw launchFailure(for: error)
        }
    }

    static func launchFailure(for error: any Error) -> ProviderQuotaReadError {
        .antigravityCLILaunchFailed(reason: AntigravityLaunchDiagnostic.message(for: error) ?? "Could not start Antigravity.")
    }

    static func read(using runner: CLIProcessRunner, identity: ExecutableFileIdentity) async throws -> ProviderQuotaSnapshot {
        // Check the command list before passing a positional argument to an older CLI.
        // agy writes help to stderr on some versions.
        let help = try await run(runner, args: ["--help"], timeout: 5)
        guard [help.stdout, help.stderr].contains(where: { data in
            String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).contains {
                $0.split(whereSeparator: \.isWhitespace).first == "usage"
            }
        }) else { throw ProviderQuotaReadError.antigravityUsageUnsupported }
        try identity.validateForTrustedPathLaunch(atPath: identity.canonicalPath)
        let result = try await run(runner, args: ["--log-file", "/dev/null", "usage", "--json"], timeout: 30)
        guard let snapshot = AntigravityCLIUsageRecord.snapshot(from: result.stdout) else {
            throw ProviderQuotaReadError.antigravityUsageNotReported
        }
        return snapshot
    }

    private static func run(_ runner: CLIProcessRunner, args: [String], timeout: TimeInterval) async throws -> (stdout: Data, stderr: Data) {
        try Task.checkCancellation()
        let events = try await runner.runStreaming(args: args, stdin: nil, outputMode: .none, timeout: timeout)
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
