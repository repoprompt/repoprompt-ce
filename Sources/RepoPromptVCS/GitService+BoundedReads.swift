import CryptoKit
import Dispatch
import Foundation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package extension GitService {
    func resolveGitBlobRepository(containing workspaceRoot: URL) async throws -> GitRepositoryLayout? {
        guard let repositoryRoot = try await findGitRoot(from: workspaceRoot) else { return nil }
        let standardizedRoot = repositoryRoot.standardizedFileURL
        let key = standardizedRoot.path
        let layout = GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: standardizedRoot)
        if let layout {
            cacheLayout(layout, forKey: key)
        } else {
            worktreeLayoutCache.removeValue(forKey: key)
        }
        return layout
    }

    // MARK: - Bounded Worktree Initialization Authority

    func resolveTreeOID(
        _ ref: String,
        in layout: GitRepositoryLayout,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitObjectID {
        guard !ref.isEmpty, ref.utf8.count <= 4096, !ref.utf8.contains(0) else {
            throw GitWorktreeInitializationError.malformedOutput("invalid tree reference")
        }
        let format = try await boundedObjectFormat(in: layout, priority: priority, timeout: .seconds(5))
        let data = try await runBoundedAuthorityGit(
            ["rev-parse", "--verify", "--end-of-options", "\(ref)^{tree}"],
            layout: layout,
            limits: .delta,
            priority: priority,
            family: .treeResolution
        )
        guard let value = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw GitWorktreeInitializationError.malformedOutput("tree object ID is not UTF-8")
        }
        return try GitObjectID(objectFormat: format, lowercaseHex: value)
    }

    func listTree(
        _ treeOID: GitObjectID,
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        limits: GitWorktreeInitializationLimits = .treeInventory,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitTreeInventorySnapshot {
        var args = [
            "ls-tree", "-r", "-t", "-z", "--full-tree",
            "--format=%(objectmode) %(objecttype) %(objectname)%x09%(path)",
            treeOID.lowercaseHex
        ]
        appendLiteralPrefix(prefix, to: &args)
        let data = try await runBoundedAuthorityGit(
            args,
            layout: layout,
            limits: limits,
            priority: priority,
            family: .treeInventory
        )
        return try GitTreeInventoryParser.parseTreeInventory(
            data,
            treeOID: treeOID,
            rootPrefix: prefix,
            limits: limits
        )
    }

    func diffTrees(
        baseTreeOID: GitObjectID,
        targetTreeOID: GitObjectID,
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        limits: GitWorktreeInitializationLimits = .delta,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> [GitTreeDeltaRecord] {
        guard baseTreeOID.objectFormat == targetTreeOID.objectFormat else {
            throw GitWorktreeInitializationError.malformedOutput("tree object formats differ")
        }
        var args = [
            "diff-tree", "-r", "--raw", "-z", "--no-commit-id",
            "--find-renames", "--find-copies", "--no-ext-diff",
            baseTreeOID.lowercaseHex, targetTreeOID.lowercaseHex
        ]
        appendLiteralPrefix(prefix, to: &args)
        let data = try await runBoundedAuthorityGit(
            args,
            layout: layout,
            limits: limits,
            priority: priority,
            family: .treeDelta
        )
        return try GitTreeInventoryParser.parseTreeDelta(
            data,
            objectFormat: baseTreeOID.objectFormat,
            rootPrefix: prefix,
            limits: limits
        )
    }

    func indexManifest(
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        limits: GitWorktreeInitializationLimits = .index,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitIndexManifest {
        let format = try await boundedObjectFormat(in: layout, priority: priority, timeout: limits.commandTimeout)
        let sparseLimits = GitWorktreeInitializationLimits(
            maximumRecordCount: 1,
            maximumOutputBytes: 16,
            maximumPathUTF8Bytes: 16,
            maximumPathDepth: 1,
            commandTimeout: limits.commandTimeout
        )
        let sparseData = try await runBoundedAuthorityGit(
            ["config", "--bool", "-z", "--get", "core.sparseCheckout"],
            layout: layout,
            limits: sparseLimits,
            priority: priority,
            family: .authorityMetadata,
            allowedExitCodes: [0, 1]
        )
        let sparseCheckoutEnabled: Bool
        if sparseData.isEmpty {
            sparseCheckoutEnabled = false
        } else if sparseData == Data("true\0".utf8) {
            sparseCheckoutEnabled = true
        } else if sparseData == Data("false\0".utf8) {
            sparseCheckoutEnabled = false
        } else {
            throw GitWorktreeInitializationError.malformedOutput("invalid core.sparseCheckout boolean")
        }
        var args = ["ls-files", "--stage", "-v", "-z"]
        appendLiteralPrefix(prefix, to: &args)
        let data = try await runBoundedAuthorityGit(
            args,
            layout: layout,
            limits: limits,
            priority: priority,
            family: .indexManifest
        )
        return try GitTreeInventoryParser.parseIndexManifest(
            data,
            objectFormat: format,
            rootPrefix: prefix,
            limits: limits,
            sparseCheckoutEnabled: sparseCheckoutEnabled
        )
    }

    func worktreeStatus(
        in layout: GitRepositoryLayout,
        prefix: GitRepositoryRelativeRootPrefix,
        includeUntracked: Bool = true,
        includeIgnored: Bool = true,
        limits: GitWorktreeInitializationLimits = .status,
        priority: GitProcessAdmissionPriority = .rootBootstrap
    ) async throws -> GitStatusPorcelainV2Snapshot {
        var args = [
            "status", "--porcelain=v2", "-z",
            includeUntracked ? "--untracked-files=all" : "--untracked-files=no"
        ]
        if includeIgnored {
            args.append("--ignored=matching")
        }
        appendLiteralPrefix(prefix, to: &args)
        let data = try await runBoundedAuthorityGit(
            args,
            layout: layout,
            limits: limits,
            priority: priority,
            family: .status
        )
        return try GitTreeInventoryParser.validateStatusSnapshot(
            data,
            rootPrefix: prefix,
            limits: limits
        )
    }

    /// Global options intentionally fixed for every Git subprocess that
    /// contributes target evidence. Local repository config remains available
    /// for data semantics, but it cannot register executable status hooks or
    /// mutable acceleration caches.
    nonisolated static func targetEvidenceGitArguments(
        _ arguments: [String]
    ) -> [String] {
        let fenced = GitReadSafety.arguments(arguments)
        return fenced.starts(with: GitReadSafety.configurationArguments)
            ? fenced : GitReadSafety.configurationArguments + fenced
    }

    func boundedConfigPath(
        _ key: String,
        layout: GitRepositoryLayout,
        priority: GitProcessAdmissionPriority
    ) async throws -> URL? {
        let limits = GitWorktreeInitializationLimits(
            maximumRecordCount: 1,
            maximumOutputBytes: 16 * 1024,
            commandTimeout: .seconds(5)
        )
        let data = try await runBoundedAuthorityGit(
            ["config", "--path", "-z", "--get", key],
            layout: layout,
            limits: limits,
            priority: priority,
            family: .authorityMetadata,
            allowedExitCodes: [0, 1]
        )
        guard !data.isEmpty else { return nil }
        guard data.last == 0 else {
            throw GitWorktreeInitializationError.malformedOutput("config path is not NUL terminated")
        }
        let records = data.dropLast().split(separator: 0, omittingEmptySubsequences: false)
        guard records.count == 1,
              let value = String(data: records[0], encoding: .utf8),
              !value.isEmpty,
              !value.contains("\0")
        else {
            throw GitWorktreeInitializationError.malformedOutput("invalid config path")
        }
        let url = value.hasPrefix("/")
            ? URL(fileURLWithPath: value)
            : layout.workTreeRoot.appendingPathComponent(value)
        return url.standardizedFileURL
    }

    func boundedObjectID(
        _ specification: String,
        objectFormat: GitObjectFormat,
        layout: GitRepositoryLayout,
        priority: GitProcessAdmissionPriority
    ) async throws -> GitObjectID {
        let data = try await runBoundedAuthorityGit(
            ["rev-parse", "--verify", "--end-of-options", specification],
            layout: layout,
            limits: .delta,
            priority: priority,
            family: .treeResolution
        )
        guard let value = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw GitWorktreeInitializationError.malformedOutput("object ID is not UTF-8")
        }
        return try GitObjectID(objectFormat: objectFormat, lowercaseHex: value)
    }

    func boundedObjectFormat(
        in layout: GitRepositoryLayout,
        priority: GitProcessAdmissionPriority,
        timeout: Duration
    ) async throws -> GitObjectFormat {
        let limits = GitWorktreeInitializationLimits(
            maximumRecordCount: 1,
            maximumOutputBytes: 64,
            commandTimeout: timeout
        )
        let data = try await runBoundedAuthorityGit(
            ["rev-parse", "--show-object-format"],
            layout: layout,
            limits: limits,
            priority: priority,
            family: .treeResolution
        )
        guard let value = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw GitWorktreeInitializationError.malformedOutput("object format is not UTF-8")
        }
        do {
            return try GitObjectFormat(gitValue: value)
        } catch {
            throw GitWorktreeInitializationError.malformedOutput("unsupported object format")
        }
    }

    func indexedGitlinkAuthorityData(
        layout: GitRepositoryLayout,
        priority: GitProcessAdmissionPriority
    ) async throws -> Data {
        try await runBoundedAuthorityGit(
            Self.targetEvidenceGitArguments(["ls-files", "--stage", "-z"]),
            layout: layout,
            limits: GitWorktreeInitializationLimits(
                maximumRecordCount: .max,
                maximumOutputBytes: 128 * 1024 * 1024,
                commandTimeout: .seconds(10)
            ),
            priority: priority,
            family: .authorityMetadata
        )
    }

    func runBoundedAuthorityGit(
        _ args: [String],
        layout: GitRepositoryLayout,
        limits: GitWorktreeInitializationLimits,
        priority: GitProcessAdmissionPriority,
        family: GitProcessCommandFamily,
        allowedExitCodes: Set<Int32> = [0]
    ) async throws -> Data {
        do {
            let (stdout, _, exitCode) = try await runGitData(
                args,
                at: layout.workTreeRoot,
                env: ["GIT_LITERAL_PATHSPECS": "1"],
                stdoutByteLimit: limits.maximumOutputBytes,
                stderrByteLimit: 64 * 1024,
                repositoryBinding: .exactWorktree(layout),
                admissionPriority: priority,
                admissionDeadline: priority == .rootBootstrap || priority == .userInitiatedAuthority
                    ? Self.gitAdmissionDeadline(after: limits.commandTimeout)
                    : nil,
                commandFamily: family,
                commandTimeout: limits.commandTimeout
            )
            guard allowedExitCodes.contains(exitCode) else {
                throw GitWorktreeInitializationError.gitFailure(exitCode: exitCode)
            }
            return stdout
        } catch GitProcessCaptureError.stdoutByteLimitExceeded,
            GitProcessCaptureError.stderrByteLimitExceeded
        {
            throw GitWorktreeInitializationError.outputLimitExceeded
        } catch GitProcessCaptureError.timedOut {
            throw GitWorktreeInitializationError.timeout
        } catch is CancellationError {
            throw CancellationError()
        }
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func gitAdmissionDeadline(
        after duration: Duration
    ) -> GitProcessAdmissionDeadline {
        let components = duration.components
        let seconds = UInt64(clamping: max(0, components.seconds))
        let attoseconds = UInt64(clamping: max(0, components.attoseconds))
        let secondsNanoseconds = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let nanoseconds = secondsNanoseconds.overflow
            ? UInt64.max
            : secondsNanoseconds.partialValue.addingReportingOverflow(attoseconds / 1_000_000_000).partialValue
        let now = DispatchTime.now().uptimeNanoseconds
        let deadline = now.addingReportingOverflow(nanoseconds)
        return GitProcessAdmissionDeadline(
            uptimeNanoseconds: deadline.overflow ? UInt64.max : deadline.partialValue
        )
    }

    nonisolated func appendLiteralPrefix(
        _ prefix: GitRepositoryRelativeRootPrefix,
        to args: inout [String]
    ) {
        guard !prefix.value.isEmpty else { return }
        args.append("--")
        args.append(prefix.value)
    }
}
