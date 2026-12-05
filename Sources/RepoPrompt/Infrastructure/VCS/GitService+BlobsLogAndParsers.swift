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
        let value: String = if stdout.hasSuffix("\n") {
            String(stdout.dropLast())
        } else {
            stdout
        }
        guard !value.isEmpty,
              !value.utf8.contains(0),
              value.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0) })
        else {
            throw GitBlobIdentityError.invalidObjectFormat(stdout)
        }
        return try GitObjectFormat(gitValue: value)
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
            let value = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty,
                  value.utf8.allSatisfy({ (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) }),
                  let size = UInt64(value)
            else {
                throw GitBlobObjectReadError.malformedSize
            }
            return size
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
        try Self.validateGitBlobPathBatch(repositoryRelativePaths)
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
        let requested = Set(repositoryRelativePaths)
        return try stdout
            .split(separator: "\0", omittingEmptySubsequences: true)
            .compactMap { raw -> GitBlobIndexEntry? in
                let record = String(raw)
                guard record.count >= 3 else {
                    throw GitBlobIdentityError.malformedGitOutput("short ls-files record")
                }
                let tag = record.first!
                let payload = record.dropFirst(2)
                guard let tab = payload.firstIndex(of: "\t") else {
                    throw GitBlobIdentityError.malformedGitOutput("ls-files record has no path separator")
                }
                let metadata = payload[..<tab].split(separator: " ", omittingEmptySubsequences: true)
                guard metadata.count == 3, let stage = Int(metadata[2]), (0 ... 3).contains(stage) else {
                    throw GitBlobIdentityError.malformedGitOutput("invalid ls-files stage record")
                }
                let path = String(payload[payload.index(after: tab)...])
                guard requested.contains(path) else { return nil }
                return GitBlobIndexEntry(
                    mode: String(metadata[0]),
                    oid: String(metadata[1]).lowercased(),
                    stage: stage,
                    path: path,
                    assumeUnchanged: tag.isLowercase,
                    skipWorktree: tag == "S" || tag == "s"
                )
            }
    }

    func gitBlobStatusRecords(
        at repositoryRoot: URL,
        repositoryRelativePaths: [String]
    ) async throws -> [GitPorcelainV2PathRecord] {
        try Self.validateGitBlobPathBatch(repositoryRelativePaths)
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
        try Self.validateGitBlobPathBatch(repositoryRelativePaths)
        let relevantAttributes = ["text", "eol", "filter", "ident", "working-tree-encoding"]
        let relevantAttributeSet = Set(relevantAttributes)
        let args = ["check-attr", "-z", "--all", "--stdin"]
        let stdout: String
        let stderr: String
        let exitCode: Int32
        do {
            (stdout, stderr, exitCode) = try await runGit(
                args,
                at: repositoryRoot,
                env: ["GIT_LITERAL_PATHSPECS": "1"],
                stdin: makePathspecStdinData(repositoryRelativePaths),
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
        guard stdout.utf8.count <= Self.gitCheckAttrOutputByteLimit else {
            throw GitBlobIdentityError.malformedGitOutput("check-attr output exceeds byte limit")
        }
        let fields = stdout.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        let completeFieldCount = fields.last == "" ? fields.count - 1 : fields.count
        guard completeFieldCount.isMultiple(of: 3), completeFieldCount / 3 <= 4096 else {
            throw GitBlobIdentityError.malformedGitOutput("invalid or oversized check-attr record set")
        }
        let requestedPaths = Set(repositoryRelativePaths)
        var relevantRecordCount = 0
        var raw: [String: [String: GitAttributeState]] = [:]
        if completeFieldCount > 0 {
            for index in stride(from: 0, to: completeFieldCount, by: 3) {
                let path = fields[index]
                let attribute = fields[index + 1]
                guard requestedPaths.contains(path) else {
                    throw GitBlobIdentityError.malformedGitOutput("unexpected check-attr path")
                }
                guard relevantAttributeSet.contains(attribute) else { continue }
                relevantRecordCount += 1
                guard relevantRecordCount <= repositoryRelativePaths.count * relevantAttributes.count else {
                    throw GitBlobIdentityError.malformedGitOutput("oversized relevant check-attr record set")
                }
                let state: GitAttributeState = switch fields[index + 2] {
                case "unset": .unset
                case "set": .set("")
                default: .set(fields[index + 2])
                }
                raw[path, default: [:]][attribute] = state
            }
        }
        var result: [String: GitBlobPathAttributes] = [:]
        for path in repositoryRelativePaths {
            let values = raw[path] ?? [:]
            result[path] = GitBlobPathAttributes(
                text: values["text"] ?? .unspecified,
                eol: values["eol"] ?? .unspecified,
                filter: values["filter"] ?? .unspecified,
                ident: values["ident"] ?? .unspecified,
                workingTreeEncoding: values["working-tree-encoding"] ?? .unspecified
            )
        }
        return result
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
            for record in filters.0.split(separator: "\0", omittingEmptySubsequences: true) {
                let value = String(record)
                guard let separator = value.firstIndex(where: { $0 == "\n" || $0 == " " }) else {
                    throw GitBlobIdentityError.malformedGitOutput("invalid filter configuration record")
                }
                drivers[String(value[..<separator]).lowercased()] = String(value[value.index(after: separator)...])
            }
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

        func booleanValue(_ result: (String, String, Int32), name: String) throws -> Bool {
            guard let value = try optionalValue(result, name: name)?.lowercased() else { return false }
            switch value {
            case "true", "yes", "on", "1": return true
            case "false", "no", "off", "0": return false
            default:
                throw GitBlobIdentityError.malformedGitOutput("invalid boolean Git configuration")
            }
        }

        return try GitCodemapAuthorityConfiguration(
            checkout: checkoutValue,
            attributesFilePath: optionalValue(attributesResult, name: "core.attributesFile"),
            sparseCheckoutEnabled: booleanValue(sparseResult, name: "core.sparseCheckout"),
            sparseCheckoutConeEnabled: booleanValue(coneResult, name: "core.sparseCheckoutCone")
        )
    }

    nonisolated static func validateGitBlobPathBatch(_ paths: [String]) throws {
        guard !paths.isEmpty, paths.count <= 256 else {
            throw GitBlobIdentityError.batchTooLarge
        }
        var bytes = 0
        for path in paths {
            let count = path.utf8.count
            guard count <= 256 * 1024 - bytes else {
                throw GitBlobIdentityError.batchTooLarge
            }
            bytes += count
            guard !path.isEmpty, !path.utf8.contains(0) else {
                throw GitBlobIdentityError.invalidRelativePath
            }
        }
    }

    /// Summary of a commit for log output.
    struct CommitSummary {
        let sha: String
        let shortSHA: String
        let author: String
        let dateISO: String
        let message: String
        let filesChanged: Int
        let insertions: Int
        let deletions: Int
    }

    /// Get commit log summaries with stats.
    func getLogSummaries(
        count: Int,
        path: String? = nil,
        at repoURL: URL
    ) async throws -> [CommitSummary] {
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

        return parseLogSummaries(stdout)
    }

    func parseLogSummaries(_ output: String) -> [CommitSummary] {
        var results: [CommitSummary] = []
        let blocks = output.components(separatedBy: "__C__").filter { !$0.isEmpty }

        for block in blocks {
            let lines = block.components(separatedBy: "\n")
            guard let headerLine = lines.first else { continue }

            let headerParts = headerLine.split(separator: "\t", maxSplits: 4).map(String.init)
            guard headerParts.count >= 5 else { continue }

            let sha = headerParts[0]
            let shortSHA = headerParts[1]
            let author = headerParts[2]
            let dateISO = headerParts[3]
            let message = headerParts[4]

            // Parse numstat lines for this commit
            var filesChanged = 0
            var insertions = 0
            var deletions = 0

            for i in 1 ..< lines.count {
                let line = lines[i].trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { continue }
                let parts = line.split(separator: "\t", maxSplits: 2).map(String.init)
                guard parts.count >= 2 else { continue }

                filesChanged += 1
                if let adds = Int(parts[0]) {
                    insertions += adds
                }
                if let dels = Int(parts[1]) {
                    deletions += dels
                }
            }

            results.append(CommitSummary(
                sha: sha,
                shortSHA: shortSHA,
                author: author,
                dateISO: dateISO,
                message: message,
                filesChanged: filesChanged,
                insertions: insertions,
                deletions: deletions
            ))
        }

        return results
    }

    /// Detailed commit info for `show` operation.
    struct CommitInfo {
        let sha: String
        let shortSHA: String
        let author: String
        let dateISO: String
        let message: String
    }

    /// Get commit info (metadata only, no diff).
    func commitInfo(ref: String, at repoURL: URL) async throws -> CommitInfo {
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

        let parts = stdout.split(separator: "\t", maxSplits: 4).map(String.init)
        guard parts.count >= 5 else {
            throw GitError(message: "Unexpected git show output format")
        }

        return CommitInfo(
            sha: parts[0],
            shortSHA: parts[1],
            author: parts[2],
            dateISO: parts[3],
            message: parts[4].trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// A single line of blame output.
    struct BlameLine {
        let line: Int
        let sha: String
        let author: String
        let dateISO: String
        let content: String
    }

    /// Get blame for a file, optionally for a specific line range.
    func blame(
        path: String,
        lineRange: ClosedRange<Int>? = nil,
        at repoURL: URL
    ) async throws -> [BlameLine] {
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

        return parseBlameOutput(stdout)
    }

    func parseBlameOutput(_ output: String) -> [BlameLine] {
        var results: [BlameLine] = []
        let lines = output.components(separatedBy: "\n")

        var currentSHA: String?
        var currentAuthor: String?
        var currentAuthorTime: String?
        var currentLineNum: Int?
        var i = 0

        while i < lines.count {
            let line = lines[i]

            // First line of a block: <sha> <origLine> <finalLine> [<numLines>]
            if line.count >= 40, !line.hasPrefix("\t") {
                let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
                if parts.count >= 3, parts[0].count == 40 {
                    currentSHA = parts[0]
                    currentLineNum = Int(parts[2])
                }
            } else if line.hasPrefix("author ") {
                currentAuthor = String(line.dropFirst("author ".count))
            } else if line.hasPrefix("author-time ") {
                // Unix timestamp
                if let timestamp = Int(line.dropFirst("author-time ".count)) {
                    let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
                    let formatter = ISO8601DateFormatter()
                    formatter.formatOptions = [.withInternetDateTime]
                    currentAuthorTime = formatter.string(from: date)
                }
            } else if line.hasPrefix("\t") {
                // Content line
                let content = String(line.dropFirst())
                if let sha = currentSHA,
                   let author = currentAuthor,
                   let time = currentAuthorTime,
                   let lineNum = currentLineNum
                {
                    results.append(BlameLine(
                        line: lineNum,
                        sha: String(sha.prefix(7)),
                        author: author,
                        dateISO: time,
                        content: content
                    ))
                }
            }

            i += 1
        }

        return results
    }

    static func shouldFallbackFromWorktreeListZError(_ stderr: String) -> Bool {
        let lowercased = stderr.lowercased()
        return lowercased.contains("unknown option")
            || lowercased.contains("unknown switch")
            || lowercased.contains("invalid option")
            || lowercased.contains("usage: git worktree")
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

    func normalizedWorktreeRecords(
        _ records: [GitWorktreePorcelainRecord],
        currentLayout: GitRepositoryLayout?,
        resolvedMainRoot: URL?
    ) -> [GitWorktreePorcelainRecord] {
        guard let currentLayout else { return records }
        let commonGitDirPath = currentLayout.commonDir.standardizedFileURL.path

        return records.compactMap { record in
            let recordPath = URL(fileURLWithPath: record.path).standardizedFileURL.path
            guard recordPath == commonGitDirPath else {
                return record
            }
            guard let resolvedMainRoot else {
                return nil
            }
            var normalized = record
            normalized.path = resolvedMainRoot.standardizedFileURL.path
            return normalized
        }
    }

    static func collapseEquivalentWorktreeAliases(
        _ records: [GitWorktreePorcelainRecord],
        resolveLayout: (URL) -> GitRepositoryLayout? = {
            GitRepositoryLayoutResolver.resolve(atWorkTreeRoot: $0)
        }
    ) throws -> WorktreeAliasResolution {
        var resolvedRecords: [ResolvedWorktreeRecord] = []
        var indexByPath: [String: Int] = [:]
        var collapsedAliasCount = 0

        for sourceRecord in records {
            let sourceURL = URL(fileURLWithPath: sourceRecord.path)
            let pathURL = sourceURL.standardizedFileURL
            var record = sourceRecord
            record.path = pathURL.path
            let layout = resolveLayout(sourceURL).map(standardizedRepositoryLayout)
            let candidate = ResolvedWorktreeRecord(record: record, pathURL: pathURL, layout: layout)

            if let existingIndex = indexByPath[pathURL.path] {
                let existing = resolvedRecords[existingIndex]
                guard repositoryLayoutsAreEquivalent(existing.layout, candidate.layout) else {
                    throw WorktreeAliasConflict.repositoryLayout
                }
                guard existing.record == candidate.record else {
                    throw WorktreeAliasConflict.recordMetadata
                }
                collapsedAliasCount += 1
                continue
            }

            indexByPath[pathURL.path] = resolvedRecords.count
            resolvedRecords.append(candidate)
        }

        return WorktreeAliasResolution(
            records: resolvedRecords,
            collapsedAliasCount: collapsedAliasCount
        )
    }

    static func repositoryLayoutsAreEquivalent(
        _ lhs: GitRepositoryLayout?,
        _ rhs: GitRepositoryLayout?
    ) -> Bool {
        guard let lhs, let rhs else { return false }
        return lhs.workTreeRoot.path == rhs.workTreeRoot.path
            && lhs.dotGitPath.path == rhs.dotGitPath.path
            && lhs.gitDir.path == rhs.gitDir.path
            && lhs.commonDir.path == rhs.commonDir.path
            && lhs.isWorktree == rhs.isWorktree
    }

    static func standardizedRepositoryLayout(_ layout: GitRepositoryLayout) -> GitRepositoryLayout {
        GitRepositoryLayout(
            workTreeRoot: layout.workTreeRoot.standardizedFileURL,
            dotGitPath: layout.dotGitPath.standardizedFileURL,
            gitDir: layout.gitDir.standardizedFileURL,
            commonDir: layout.commonDir.standardizedFileURL,
            isWorktree: layout.isWorktree
        )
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
        let normalizedRecords = normalizedWorktreeRecords(
            records.filter { !$0.isBare },
            currentLayout: currentLayout,
            resolvedMainRoot: resolvedMainRoot
        )
        guard !normalizedRecords.isEmpty else { return [] }

        let aliasResolution: WorktreeAliasResolution
        do {
            aliasResolution = try Self.collapseEquivalentWorktreeAliases(normalizedRecords)
        } catch let conflict as WorktreeAliasConflict {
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

    func parseStatusOutput(_ output: String) -> [UncommittedFile] {
        output
            .split(separator: "\n")
            .compactMap { raw in
                let line = String(raw)

                guard line.count >= 3 else { return nil }

                let statusCode = String(line.prefix(2))
                let status = statusCode.trimmingCharacters(in: .whitespaces)

                let pathStart = line.index(line.startIndex, offsetBy: 3)
                var path = String(line[pathStart...])
                // Handle rename/copy lines which look like: "R  old/path -> new/path"
                if status.hasPrefix("R") || status.hasPrefix("C"),
                   let arrowRange = path.range(of: " -> ")
                {
                    path = String(path[arrowRange.upperBound...])
                }

                guard !path.hasSuffix("/") else { return nil }

                return UncommittedFile(path: path, status: status)
            }
    }

    func makePathspecStdinData(_ files: [String]) -> Data {
        var data = Data()
        for path in files {
            if let encoded = path.data(using: .utf8) {
                data.append(encoded)
            }
            data.append(0)
        }
        return data
    }

    func shouldFallbackFromPathspecError(_ error: Error) -> Bool {
        guard let gitError = error as? GitError else { return false }
        let message = gitError.message.lowercased()
        return message.contains("unknown option") || message.contains("pathspec-from-file")
    }

    func parseBranchOutput(_ output: String) -> [Branch] {
        output
            .split(separator: "\n")
            .compactMap { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { return nil }

                let isCurrent = trimmed.hasPrefix("*")
                let name = isCurrent ?
                    String(trimmed.dropFirst(2)) :
                    String(trimmed)

                return Branch(name: name, isCurrent: isCurrent, lastCommitDate: nil)
            }
    }

    func parseBranchOutputWithDates(_ output: String) -> [Branch] {
        output
            .split(separator: "\n")
            .compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 2).map(String.init)
                guard parts.count >= 2 else { return nil }

                let name = parts[0]
                let dateString = parts[1]
                let isCurrent = parts.count > 2 && parts[2] == "*"
                let date = parseGitDate(dateString)

                return Branch(name: name, isCurrent: isCurrent, lastCommitDate: date)
            }
    }

    func parseTagOutputWithDates(_ output: String) -> [Tag] {
        output
            .split(separator: "\n")
            .compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                guard !parts.isEmpty else { return nil }

                let name = parts[0]
                let date = parts.count > 1 ? parseGitDate(parts[1]) : nil

                return Tag(name: name, commitDate: date)
            }
    }

    /// Accept both Git's "yyyy-MM-dd HH:mm:ss Z" (e.g. "+0000") and RFC3339
    static let gitDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return df
    }()

    static let rfc3339Formatter: ISO8601DateFormatter = {
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime, .withSpaceBetweenDateAndTime]
        return df
    }()

    func parseGitDate(_ s: String) -> Date? {
        if let d = Self.gitDateFormatter.date(from: s) { return d }
        return Self.rfc3339Formatter.date(from: s)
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

    /// Decode NUL-framed machine output and join on exact bytes, never pretty-text spelling.
    nonisolated func parseNumstatOutput(_ output: Data) throws -> [GitDiffPath: (Int?, Int?)] {
        var map: [GitDiffPath: (Int?, Int?)] = [:]
        for record in try GitDiffMachineRecords.numstat(output) {
            map[record.path] = (record.additions, record.deletions)
        }
        return map
    }

    nonisolated func parseNameStatusOutput(_ output: Data) throws -> [GitDiffPath: String] {
        var map: [GitDiffPath: String] = [:]
        for record in try GitDiffMachineRecords.nameStatus(output) {
            map[record.path] = String(record.status.prefix(1))
        }
        return map
    }
}
