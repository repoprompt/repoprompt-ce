import CryptoKit
import Darwin
import Foundation
import OSLog
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptProcess
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension GitService {
    func gitBlobObjectFormat(at repositoryRoot: URL) async throws -> GitObjectFormat {
        let (stdout, stderr, exitCode) = try await runGit(
            ["rev-parse", "--show-object-format"],
            at: repositoryRoot,
            admissionPriority: .codemapDemand,
            commandFamily: .codemapAuthority
        )
        guard exitCode == 0 else {
            throw GitBlobIdentityError.unsupportedGit(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return try GitOutputParsers.parseGitBlobObjectFormat(stdout)
    }

    func gitBlobObjectSize(in layout: GitRepositoryLayout, oid: GitBlobOID) async throws -> UInt64 {
        do {
            let (stdout, _, exitCode) = try await runGit(
                ["cat-file", "-s", oid.lowercaseHex],
                at: layout.workTreeRoot,
                stdoutByteLimit: Self.gitBlobSizeOutputByteLimit,
                stderrByteLimit: Self.gitBlobDiagnosticOutputByteLimit,
                repositoryBinding: .exactObjectRead(layout),
                admissionPriority: .codemapDemand,
                commandFamily: .codemapAuthority
            )
            guard exitCode == 0 else { throw GitBlobObjectReadError.unavailable }
            return try GitOutputParsers.parseGitBlobObjectSize(stdout)
        } catch GitProcessCaptureError.stdoutByteLimitExceeded {
            throw GitBlobObjectReadError.stdoutLimitExceeded
        } catch GitProcessCaptureError.stderrByteLimitExceeded {
            throw GitBlobObjectReadError.stderrLimitExceeded
        }
    }

    func gitBlobObjectBytes(
        in layout: GitRepositoryLayout,
        oid: GitBlobOID,
        expectedByteCount: Int
    ) async throws -> Data {
        let (captureLimit, overflow) = expectedByteCount.addingReportingOverflow(1)
        guard expectedByteCount >= 0, !overflow else {
            throw GitBlobObjectReadError.stdoutLimitExceeded
        }
        do {
            let (stdout, _, exitCode) = try await runGitData(
                ["cat-file", "blob", oid.lowercaseHex],
                at: layout.workTreeRoot,
                stdoutByteLimit: captureLimit,
                stderrByteLimit: Self.gitBlobDiagnosticOutputByteLimit,
                repositoryBinding: .exactObjectRead(layout),
                admissionPriority: .codemapDemand,
                commandFamily: .codemapAuthority
            )
            guard exitCode == 0 else { throw GitBlobObjectReadError.unavailable }
            return stdout
        } catch GitProcessCaptureError.stdoutByteLimitExceeded {
            throw GitBlobObjectReadError.stdoutLimitExceeded
        } catch GitProcessCaptureError.stderrByteLimitExceeded {
            throw GitBlobObjectReadError.stderrLimitExceeded
        }
    }

    func gitBlobIndexEntries(
        at repositoryRoot: URL,
        repositoryRelativePaths: [String]
    ) async throws -> [GitBlobIndexEntry] {
        try GitOutputParsers.validateGitBlobPathBatch(repositoryRelativePaths)
        var args = ["ls-files", "--stage", "-v", "-z", "--"]
        args.append(contentsOf: repositoryRelativePaths)
        let (stdout, stderr, exitCode) = try await runGit(
            args,
            at: repositoryRoot,
            env: ["GIT_LITERAL_PATHSPECS": "1"],
            admissionPriority: .codemapDemand,
            commandFamily: .codemapAuthority
        )
        guard exitCode == 0 else {
            throw GitError(message: "git ls-files for blob identity failed: \(stderr)")
        }
        return try GitOutputParsers.parseGitBlobIndexEntries(
            stdout,
            requestedPaths: Set(repositoryRelativePaths)
        )
    }

    func gitBlobStatusRecords(
        at repositoryRoot: URL,
        repositoryRelativePaths: [String]
    ) async throws -> [GitPorcelainV2PathRecord] {
        try GitOutputParsers.validateGitBlobPathBatch(repositoryRelativePaths)
        var args = [
            "status", "--porcelain=v2", "-z", "--untracked-files=all", "--ignored=matching", "--"
        ]
        args.append(contentsOf: repositoryRelativePaths)
        let (stdout, stderr, exitCode) = try await runGit(
            args,
            at: repositoryRoot,
            env: ["GIT_LITERAL_PATHSPECS": "1"],
            admissionPriority: .codemapDemand,
            commandFamily: .codemapAuthority
        )
        guard exitCode == 0 else {
            throw GitError(message: "git status for blob identity failed: \(stderr)")
        }
        let requested = Set(repositoryRelativePaths)
        return try GitStatusPorcelainV2Parser.parse(stdout).pathRecords.filter { record in
            requested.contains(record.path) || {
                if case let .renamedOrCopied(originalPath, _) = record.kind {
                    return requested.contains(originalPath)
                }
                return false
            }()
        }
    }

    func gitBlobAttributes(
        at repositoryRoot: URL,
        repositoryRelativePaths: [String]
    ) async throws -> [String: GitBlobPathAttributes] {
        try GitOutputParsers.validateGitBlobPathBatch(repositoryRelativePaths)
        let args = ["check-attr", "-z", "--all", "--stdin"]
        let stdout: String
        let stderr: String
        let exitCode: Int32
        do {
            (stdout, stderr, exitCode) = try await runGit(
                args,
                at: repositoryRoot,
                env: ["GIT_LITERAL_PATHSPECS": "1"],
                stdin: GitOutputParsers.makePathspecStdinData(repositoryRelativePaths),
                stdoutByteLimit: Self.gitCheckAttrOutputByteLimit,
                admissionPriority: .codemapDemand,
                commandFamily: .codemapAuthority
            )
        } catch GitProcessCaptureError.stdoutByteLimitExceeded {
            throw GitBlobIdentityError.malformedGitOutput("check-attr output exceeds byte limit")
        }
        guard exitCode == 0 else {
            throw GitError(message: "git check-attr for blob identity failed: \(stderr)")
        }
        return try GitOutputParsers.parseGitBlobAttributes(
            stdout,
            repositoryRelativePaths: repositoryRelativePaths,
            byteLimit: Self.gitCheckAttrOutputByteLimit
        )
    }

    func gitBlobCheckoutConfiguration(at repositoryRoot: URL) async throws -> GitBlobCheckoutConfiguration {
        async let autoCRLFResult = runGit(
            ["config", "--get", "core.autocrlf"],
            at: repositoryRoot,
            admissionPriority: .codemapDemand,
            commandFamily: .codemapAuthority
        )
        async let eolResult = runGit(
            ["config", "--get", "core.eol"],
            at: repositoryRoot,
            admissionPriority: .codemapDemand,
            commandFamily: .codemapAuthority
        )
        async let filtersResult = runGit(
            ["config", "--null", "--get-regexp", "^filter\\..*\\.(clean|smudge|process|required)$"],
            at: repositoryRoot,
            admissionPriority: .codemapDemand,
            commandFamily: .codemapAuthority
        )
        let (autoCRLF, eol, filters) = try await (autoCRLFResult, eolResult, filtersResult)
        func optionalValue(_ result: (String, String, Int32), name: String) throws -> String? {
            if result.2 == 1 { return nil }
            guard result.2 == 0 else {
                throw GitError(message: "git config --get \(name) failed: \(result.1)")
            }
            let value = result.0.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value.lowercased()
        }
        var drivers: [String: String] = [:]
        if filters.2 != 1 {
            guard filters.2 == 0 else {
                throw GitError(message: "git config filter query failed: \(filters.1)")
            }
            drivers = try GitOutputParsers.parseGitBlobFilterDrivers(filters.0)
        }
        return try GitBlobCheckoutConfiguration(
            coreAutoCRLF: optionalValue(autoCRLF, name: "core.autocrlf"),
            coreEOL: optionalValue(eol, name: "core.eol"),
            filterDriverConfiguration: drivers
        )
    }

    func gitCodemapAuthorityConfiguration(at repositoryRoot: URL) async throws
        -> GitCodemapAuthorityConfiguration
    {
        async let checkout = gitBlobCheckoutConfiguration(at: repositoryRoot)
        async let attributesFile = runGit(
            ["config", "--path", "--get", "core.attributesFile"],
            at: repositoryRoot,
            admissionPriority: .codemapDemand,
            commandFamily: .codemapAuthority
        )
        async let sparseCheckout = runGit(
            ["config", "--bool", "--get", "core.sparseCheckout"],
            at: repositoryRoot,
            admissionPriority: .codemapDemand,
            commandFamily: .codemapAuthority
        )
        async let sparseCone = runGit(
            ["config", "--bool", "--get", "core.sparseCheckoutCone"],
            at: repositoryRoot,
            admissionPriority: .codemapDemand,
            commandFamily: .codemapAuthority
        )
        let (checkoutValue, attributesResult, sparseResult, coneResult) = try await (
            checkout, attributesFile, sparseCheckout, sparseCone
        )

        func optionalValue(_ result: (String, String, Int32), name: String) throws -> String? {
            if result.2 == 1 { return nil }
            guard result.2 == 0 else {
                throw GitError(message: "git config --get \(name) failed")
            }
            let value = result.0.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }

        return try GitCodemapAuthorityConfiguration(
            checkout: checkoutValue,
            attributesFilePath: optionalValue(attributesResult, name: "core.attributesFile"),
            sparseCheckoutEnabled: GitOutputParsers.parseGitBooleanConfig(
                optionalValue(sparseResult, name: "core.sparseCheckout")
            ),
            sparseCheckoutConeEnabled: GitOutputParsers.parseGitBooleanConfig(
                optionalValue(coneResult, name: "core.sparseCheckoutCone")
            )
        )
    }

    /// Get commit log summaries with stats.
    func getLogSummaries(
        count: Int,
        path: String? = nil,
        at repoURL: URL
    ) async throws -> [VCSCommitSummary] {
        // Use a custom format with a separator to parse commits
        // Format: __C__<sha>\t<short>\t<author>\t<date>\t<subject>
        // Followed by --numstat lines
        var args = [
            "log",
            "-n", "\(count)",
            "--date=iso-strict",
            "--pretty=format:__C__%H%x09%h%x09%an%x09%ad%x09%s",
            "--numstat",
            "--no-ext-diff",
            "--no-textconv",
            "--color=never"
        ]
        if let path, !path.isEmpty {
            args.append("--")
            args.append(path)
        }

        let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL)
        guard exitCode == 0 else {
            throw GitError(message: "git log failed: \(stderr)")
        }

        return GitOutputParsers.parseLogSummaries(stdout)
    }

    /// Get commit info (metadata only, no diff).
    func commitInfo(ref: String, at repoURL: URL) async throws -> VCSCommitInfo {
        try GitRevisionArgument.validate(ref)
        let args = [
            "show",
            "-s",
            "--date=iso-strict",
            "--format=%H%x09%h%x09%an%x09%ad%x09%B",
            "--no-ext-diff",
            "--no-textconv",
            "--color=never",
            // Peel annotated tags so their headers cannot enter the commit metadata.
            "\(ref)^{commit}",
            "--"
        ]
        let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL)
        guard exitCode == 0 else {
            throw GitError(message: "git show failed: \(stderr)")
        }

        return try GitOutputParsers.parseCommitInfo(stdout)
    }

    /// Get blame for a file, optionally for a specific line range.
    func blame(
        path: String,
        lineRange: ClosedRange<Int>? = nil,
        at repoURL: URL
    ) async throws -> [VCSBlameLine] {
        var args = [
            "blame",
            "--line-porcelain"
        ]
        if let range = lineRange {
            args.append("-L")
            args.append("\(range.lowerBound),\(range.upperBound)")
        }
        args.append("--")
        args.append(path)

        let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL)
        guard exitCode == 0 else {
            throw GitError(message: "git blame failed: \(stderr)")
        }

        return GitOutputParsers.parseBlameOutput(stdout)
    }

    func resolveMainWorktreeRoot(
        for layout: GitRepositoryLayout,
        at repoURL: URL
    ) async -> URL? {
        if let knownRoot = layout.knownMainWorktreeRoot {
            return knownRoot
        }

        let queries: [(arguments: [String], directory: URL, requiresRepoContext: Bool)] = [
            (["config", "--path", "--get", "core.worktree"], repoURL, true),
            (["--git-dir", layout.commonDir.path, "config", "--worktree", "--path", "--get", "core.worktree"], layout.commonDir, false)
        ]
        for query in queries {
            guard let result = try? await runGit(
                query.arguments,
                at: query.directory,
                requiresRepoContext: query.requiresRepoContext
            ), result.2 == 0
            else {
                continue
            }
            let rawPath = result.0.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawPath.isEmpty else { continue }

            let candidate = if rawPath.hasPrefix("/") {
                URL(fileURLWithPath: rawPath).standardizedFileURL
            } else {
                layout.commonDir.appendingPathComponent(rawPath).standardizedFileURL
            }
            guard let candidateLayout = getLayout(for: candidate),
                  !candidateLayout.isLinkedWorktree,
                  candidateLayout.commonDir.standardizedFileURL.path == layout.commonDir.standardizedFileURL.path
            else {
                continue
            }
            return candidate
        }
        return nil
    }

    func makeWorktreeDescriptors(
        from records: [GitWorktreePorcelainRecord],
        currentRepoURL: URL
    ) async throws -> [GitWorktreeDescriptor] {
        let currentLayout = getLayout(for: currentRepoURL)
        let resolvedMainRoot: URL? = if let currentLayout {
            await resolveMainWorktreeRoot(for: currentLayout, at: currentRepoURL)
        } else {
            nil
        }
        let normalizedRecords = GitWorktreePorcelainParser.normalizedWorktreeRecords(
            records.filter { !$0.isBare },
            currentLayout: currentLayout,
            resolvedMainRoot: resolvedMainRoot
        )
        guard !normalizedRecords.isEmpty else { return [] }

        let aliasResolution: GitWorktreeAliasResolution
        do {
            aliasResolution = try GitWorktreePorcelainParser.collapseEquivalentWorktreeAliases(normalizedRecords)
        } catch let conflict as GitWorktreeAliasConflict {
            Self.worktreeListLogger.error(
                "git worktree standardized-path alias conflict kind=\(conflict.rawValue, privacy: .public) record_count=\(normalizedRecords.count, privacy: .public)"
            )
            throw GitError(
                message: "git worktree list returned conflicting \(conflict.rawValue) for one standardized checkout path"
            )
        }

        if aliasResolution.collapsedAliasCount > 0 {
            Self.worktreeListLogger.notice(
                "git worktree standardized-path aliases collapsed record_count=\(normalizedRecords.count, privacy: .public) unique_count=\(aliasResolution.records.count, privacy: .public) collapsed_count=\(aliasResolution.collapsedAliasCount, privacy: .public)"
            )
        }

        let commonGitDir = currentLayout?.commonDir
            ?? aliasResolution.records.lazy.compactMap(\.layout).first?.commonDir
        guard let commonGitDir else {
            throw GitError(message: "git worktree list succeeded but repository layout could not be resolved")
        }

        let discoveredMainRoot = aliasResolution.records.first { resolvedRecord in
            resolvedRecord.layout.map { !$0.isLinkedWorktree } ?? false
        }.map(\.pathURL)
        let mainURL = resolvedMainRoot ?? discoveredMainRoot
        let repository = GitWorktreeIdentity.repositoryIdentity(
            commonGitDir: commonGitDir,
            mainWorktreeRoot: mainURL
        )
        let currentPath = currentRepoURL.standardizedFileURL.path

        return aliasResolution.records.map { resolvedRecord in
            let record = resolvedRecord.record
            let pathURL = resolvedRecord.pathURL
            let path = pathURL.path
            let layout = resolvedRecord.layout
            let gitDir = layout?.gitDir.standardizedFileURL
            let isMain: Bool = if let layout {
                !layout.isLinkedWorktree
            } else {
                mainURL?.path == path && !record.isBare
            }
            let worktreeID = GitWorktreeIdentity.worktreeID(
                repositoryID: repository.repositoryID,
                gitDir: gitDir,
                isMain: isMain,
                path: pathURL
            )

            return GitWorktreeDescriptor(
                worktreeID: worktreeID,
                repository: repository,
                path: path,
                gitDir: gitDir?.path,
                name: pathURL.lastPathComponent.isEmpty ? nil : pathURL.lastPathComponent,
                branch: record.branch,
                head: record.head,
                isMain: isMain,
                isCurrent: path == currentPath,
                isDetached: record.isDetached,
                isLocked: record.isLocked,
                lockReason: record.lockReason,
                isPrunable: record.isPrunable,
                prunableReason: record.prunableReason
            )
        }
    }

    func untrackedLineStats(for path: String, repoURL: URL) -> (additions: Int?, deletions: Int?) {
        let fileURL = repoURL.appendingPathComponent(path)
        let key = UntrackedStatsKey(root: repoURL.standardizedFileURL.path, path: path)
        // lstat deliberately makes symlinks uncacheable; their existing read behavior is unchanged.
        // ctime also catches many same-size writes with restored mtime. Metadata collisions on
        // coarse filesystems remain possible; this is a statistics cache, not content authority.
        let fingerprint = try? FileContentFingerprintReader.fingerprint(atPath: fileURL.path)
        if let fingerprint, var cached = untrackedStatsCache[key], cached.fingerprint == fingerprint {
            cached.lastUsed = Date()
            untrackedStatsCache[key] = cached
            return (cached.additions, cached.deletions)
        }
        untrackedStatsCache.removeValue(forKey: key)
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return (nil, nil)
        }
        #if DEBUG
            untrackedStatsReadCount += 1
        #endif
        let openedFingerprint = try? FileContentFingerprintReader.fingerprint(fileDescriptor: handle.fileDescriptor)
        var stats: (additions: Int?, deletions: Int?) = (nil, nil)
        var cacheable = false
        defer {
            // Never retain partial reads, non-regular files, or content changed/replaced during reading.
            if cacheable, untrackedStatsCache.count < untrackedStatsCacheLimit,
               let fingerprint, openedFingerprint == fingerprint,
               (try? FileContentFingerprintReader.fingerprint(fileDescriptor: handle.fileDescriptor)) == fingerprint,
               (try? FileContentFingerprintReader.fingerprint(atPath: fileURL.path)) == fingerprint
            {
                untrackedStatsCache[key] = CachedUntrackedStats(
                    fingerprint: fingerprint, additions: stats.additions, deletions: stats.deletions, lastUsed: Date()
                )
            }
            try? handle.close()
        }

        let chunkSize = 64 * 1024
        var sawData = false
        var lineCount = 0
        var lastByte: UInt8?

        while true {
            let data: Data
            do {
                guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    cacheable = true
                    break
                }
                data = chunk
            } catch {
                break
            }
            sawData = true
            let isText = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for byte in bytes {
                    if byte == 0 { return false }
                    if byte == 0x0A { lineCount += 1 }
                }
                lastByte = bytes.last
                return true
            }
            guard isText else {
                cacheable = true
                return stats
            }
        }

        if sawData {
            if let lastByte, lastByte != 0x0A {
                lineCount += 1
            }
        }
        stats = (lineCount, 0)
        return stats
    }
}
