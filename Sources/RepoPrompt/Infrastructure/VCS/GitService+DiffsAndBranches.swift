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
    func getUncommittedFiles(at repoURL: URL) async throws -> [UncommittedFile] {
        try await requireCompleteWorkingTreeInspection(at: repoURL)
        let (stdout, stderr, exitCode) = try await runGit(
            ["status", "--porcelain", "--untracked-files=all"],
            at: repoURL
        )

        guard exitCode == 0 else {
            throw GitError(message: "git status failed: \(stderr)")
        }

        return parseStatusOutput(stdout)
    }

    /// Get the current HEAD SHA for the repository.
    func getHeadSHA(at repoURL: URL) async throws -> String {
        let (stdout, stderr, exitCode) = try await runGit(
            ["rev-parse", "HEAD"],
            at: repoURL
        )
        guard exitCode == 0 else {
            throw GitError(
                message: "git rev-parse failed in repository \(repoURL.standardizedFileURL.path) for requested HEAD: \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
            )
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolve any ref (branch, tag, commit-ish) to a SHA.
    func getRefSHA(at repoURL: URL, ref: String) async throws -> String {
        try GitRevisionArgument.validate(ref)
        let (stdout, stderr, exitCode) = try await runGit(
            ["rev-parse", "--verify", "--end-of-options", ref],
            at: repoURL
        )
        guard exitCode == 0 else {
            throw GitError(
                message: "git rev-parse failed in repository \(repoURL.standardizedFileURL.path) for requested ref '\(ref)': \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
            )
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Get git status output in porcelain format with NUL delimiters.
    func getStatusPorcelainZ(at repoURL: URL) async throws -> Data {
        try await requireCompleteWorkingTreeInspection(at: repoURL)
        let (stdout, stderr, exitCode) = try await runGit(
            ["status", "--porcelain", "-z", "--untracked-files=all"],
            at: repoURL
        )
        guard exitCode == 0 else {
            throw GitError(message: "git status --porcelain -z failed: \(stderr)")
        }
        return Data(stdout.utf8)
    }

    /// Get a status fingerprint for staleness detection.
    func getStatusFingerprint(at repoURL: URL, baseRef: String = "HEAD") async throws -> GitDiffFingerprint {
        let headSHA = try await getHeadSHA(at: repoURL)
        let baseRefSHA = if baseRef == "HEAD" {
            headSHA
        } else {
            try await getRefSHA(at: repoURL, ref: baseRef)
        }
        let statusData = try await getStatusPorcelainZ(at: repoURL)
        var fingerprintData = Data()
        fingerprintData.append(statusData)
        fingerprintData.append(0)
        fingerprintData.append(Data(baseRefSHA.utf8))
        fingerprintData.append(0)

        // Include per-path size/mtime to invalidate cache when modified file content changes.
        let paths = MCPToolWorkCountDiagnostics.measureGitParse {
            changedPathsFromPorcelainZ(statusData)
        }
        let fm = FileManager.default
        for path in Set(paths).sorted() {
            fingerprintData.append(Data(path.utf8))
            fingerprintData.append(0)
            let absPath = repoURL.appendingPathComponent(path).path
            if let attrs = try? fm.attributesOfItem(atPath: absPath) {
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? -1
                let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
                fingerprintData.append(Data("\(size)\t\(mtime)".utf8))
            } else {
                fingerprintData.append(Data("missing".utf8))
            }
            fingerprintData.append(0)
        }
        let statusHash = MCPToolWorkCountDiagnostics.measureGitParse {
            sha256Hex(fingerprintData)
        }
        return GitDiffFingerprint(
            headSHA: headSHA,
            baseRef: baseRef,
            statusHash: statusHash,
            generatedAt: Date()
        )
    }

    func changedPathsFromPorcelainZ(_ data: Data) -> [String] {
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            return []
        }

        let entries = text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var paths: [String] = []
        var i = 0
        while i < entries.count {
            let entry = entries[i]
            guard entry.count >= 3 else {
                i += 1
                continue
            }

            let indexStatus = entry[entry.startIndex]
            let pathStart = entry.index(entry.startIndex, offsetBy: 3)
            let path1 = String(entry[pathStart...])
            guard !path1.isEmpty else {
                i += 1
                continue
            }

            // Renames/copies include a second path after NUL; prefer destination.
            if indexStatus == "R" || indexStatus == "C" {
                if i + 1 < entries.count, !entries[i + 1].isEmpty {
                    paths.append(entries[i + 1])
                } else {
                    paths.append(path1)
                }
                i += 2
                continue
            }

            paths.append(path1)
            i += 1
        }

        return paths
    }

    /// Get diff between specified branch and working tree
    func getDiff(from branch: String, at repoURL: URL) async throws -> String {
        try GitRevisionArgument.validate(branch)
        // Compare branch to working tree to include all uncommitted changes
        let (stdout, stderr, exitCode) = try await runGit(
            ["diff", branch],
            at: repoURL
        )

        guard exitCode == 0 || exitCode == 1 else {
            throw GitError(message: "git diff failed: \(stderr)")
        }

        return stdout
    }

    /// Get diff between specified branch and working tree for specific files
    func getDiff(from branch: String, for files: [String], at repoURL: URL) async throws -> String {
        try GitRevisionArgument.validate(branch)
        // Prefer normal argv for smaller file sets (compatibility),
        // use pathspec-from-file when args are large, and chunk as a fallback.
        let maxChunk = 3000
        let pathspecByteLimit = 128 * 1024
        let pathspecBytes = files.reduce(0) { $0 + $1.lengthOfBytes(using: .utf8) + 1 }

        if !files.isEmpty, pathspecBytes >= pathspecByteLimit {
            do {
                let stdin = makePathspecStdinData(files)
                let args = ["diff", "--pathspec-from-file=-", "--pathspec-file-nul", branch]
                let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL, stdin: stdin)
                guard exitCode == 0 || exitCode == 1 else {
                    throw GitError(message: "git diff failed: \(stderr)")
                }
                return stdout
            } catch {
                if !shouldFallbackFromPathspecError(error) {
                    throw error
                }
            }
        }

        if files.count <= maxChunk {
            var args = ["diff", branch, "--"]
            args.append(contentsOf: files)
            let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL)
            guard exitCode == 0 || exitCode == 1 else {
                throw GitError(message: "git diff failed: \(stderr)")
            }
            return stdout
        }

        var combined = ""
        for chunk in files.chunked(into: maxChunk) {
            var args = ["diff", branch, "--"]
            args.append(contentsOf: chunk)
            let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL)
            guard exitCode == 0 || exitCode == 1 else {
                throw GitError(message: "git diff failed: \(stderr)")
            }
            if !stdout.isEmpty {
                combined += stdout
                if !combined.hasSuffix("\n") { combined += "\n" }
            }
        }
        return combined
    }

    /// Split a unified diff output into per-file diff strings.
    static func splitUnifiedDiffByFile(_ diff: String) -> [String: String] {
        guard !diff.isEmpty else { return [:] }
        let endsWithNewline = diff.hasSuffix("\n")
        let lines = diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var result: [String: String] = [:]
        var currentBlock: [String] = []

        for line in lines {
            if line.hasPrefix("diff --git ") {
                finalizeUnifiedDiffBlock(currentBlock, endsWithNewline: endsWithNewline, into: &result)
                currentBlock = [line]
                continue
            }
            guard !currentBlock.isEmpty else { continue }
            currentBlock.append(line)
        }

        finalizeUnifiedDiffBlock(currentBlock, endsWithNewline: endsWithNewline, into: &result)
        return result
    }

    static func finalizeUnifiedDiffBlock(
        _ block: [String],
        endsWithNewline: Bool,
        into result: inout [String: String]
    ) {
        guard !block.isEmpty, let path = canonicalPath(forUnifiedDiffBlock: block) else { return }
        var text = block.joined(separator: "\n")
        if endsWithNewline, !text.hasSuffix("\n") {
            text += "\n"
        }
        result[path] = text
    }

    struct PatchHeaderPaths {
        let oldPath: String
        let newPath: String
        let prefixes: Set<String>
    }

    static func canonicalPath(forUnifiedDiffBlock block: [String]) -> String? {
        var headerPaths: PatchHeaderPaths?
        var renameToPath: String?
        var copyToPath: String?
        var plusPath: String?
        var minusPath: String?

        for line in block {
            if line.hasPrefix("diff --git ") {
                headerPaths = parseDiffGitHeaderPaths(line)
                continue
            }
            if line.hasPrefix("rename to ") {
                renameToPath = parseGitPathRemainder(String(line.dropFirst("rename to ".count)))
                continue
            }
            if line.hasPrefix("copy to ") {
                copyToPath = parseGitPathRemainder(String(line.dropFirst("copy to ".count)))
                continue
            }
            if line.hasPrefix("+++ ") {
                plusPath = parseGitPathRemainder(String(line.dropFirst("+++ ".count))).flatMap {
                    normalizePatchHeaderPath($0, stripping: headerPaths?.prefixes)
                }
                continue
            }
            if line.hasPrefix("--- ") {
                minusPath = parseGitPathRemainder(String(line.dropFirst("--- ".count))).flatMap {
                    normalizePatchHeaderPath($0, stripping: headerPaths?.prefixes)
                }
                continue
            }
            if line.hasPrefix("@@") {
                break
            }
        }

        return renameToPath ?? copyToPath ?? plusPath ?? minusPath ?? headerPaths?.newPath ?? headerPaths?.oldPath
    }

    static func parseDiffGitHeaderPaths(_ line: String) -> PatchHeaderPaths? {
        let prefix = "diff --git "
        guard line.hasPrefix(prefix) else { return nil }
        let remainder = String(line.dropFirst(prefix.count))
        let tokens = parseDiffGitTokens(remainder)
        let prefixes = patchHeaderPrefixes(oldRawPath: tokens.first, newRawPath: tokens.dropFirst().first)
        guard tokens.count >= 2,
              let oldPath = normalizePatchHeaderPath(tokens[0], stripping: prefixes),
              let newPath = normalizePatchHeaderPath(tokens[1], stripping: prefixes)
        else {
            return nil
        }
        return PatchHeaderPaths(oldPath: oldPath, newPath: newPath, prefixes: prefixes)
    }

    static func parseGitPathRemainder(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.first == "\"" {
            return parseDiffGitTokens(trimmed).first
        }
        return trimmed
    }

    static func normalizePatchHeaderPath(_ rawPath: String, stripping prefixes: Set<String>? = nil) -> String? {
        var normalized = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized != "/dev/null" else { return nil }
        let prefixes = prefixes ?? defaultPatchHeaderPrefixes
        if prefixes.contains(String(normalized.prefix(2))) {
            normalized = String(normalized.dropFirst(2))
        }
        if normalized.hasPrefix("./") {
            normalized = String(normalized.dropFirst(2))
        }
        return normalized.isEmpty ? nil : normalized
    }

    static let defaultPatchHeaderPrefixes: Set<String> = ["a/", "b/"]

    static let knownPatchHeaderPrefixPairs: [(old: String, new: String)] = [
        ("a/", "b/"),
        ("c/", "w/"),
        ("i/", "w/"),
        ("o/", "w/"),
        ("1/", "2/")
    ]

    static func patchHeaderPrefixes(oldRawPath: String?, newRawPath: String?) -> Set<String> {
        guard let oldRawPath,
              let newRawPath,
              let oldPrefix = patchHeaderPrefix(in: oldRawPath),
              let newPrefix = patchHeaderPrefix(in: newRawPath),
              knownPatchHeaderPrefixPairs.contains(where: { $0.old == oldPrefix && $0.new == newPrefix })
        else {
            return defaultPatchHeaderPrefixes
        }
        return [oldPrefix, newPrefix]
    }

    static func patchHeaderPrefix(in rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }
        let prefix = String(trimmed.prefix(2))
        guard knownPatchHeaderPrefixPairs.contains(where: { $0.old == prefix || $0.new == prefix }) else {
            return nil
        }
        return prefix
    }

    static func parseDiffGitTokens(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var isQuoted = false
        var idx = input.startIndex

        while idx < input.endIndex {
            let ch = input[idx]
            if isQuoted {
                if ch == "\\" {
                    let next = input.index(after: idx)
                    if next >= input.endIndex { break }
                    let escaped = input[next]
                    if let octal = parseOctalEscape(escaped, input: input, start: next) {
                        current.append(octal.character)
                        idx = octal.nextIndex
                        continue
                    }
                    current.append(unescapeGitDiffCharacter(escaped))
                    idx = input.index(after: next)
                    continue
                }
                if ch == "\"" {
                    isQuoted = false
                    idx = input.index(after: idx)
                    continue
                }
                current.append(ch)
                idx = input.index(after: idx)
                continue
            }

            if ch == "\"" {
                isQuoted = true
                idx = input.index(after: idx)
                continue
            }
            if ch == " " {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                idx = input.index(after: idx)
                continue
            }
            current.append(ch)
            idx = input.index(after: idx)
        }

        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    static func unescapeGitDiffCharacter(_ ch: Character) -> Character {
        switch ch {
        case "n": "\n"
        case "t": "\t"
        case "r": "\r"
        case "\"": "\""
        case "\\": "\\"
        default: ch
        }
    }

    static func parseOctalEscape(
        _ first: Character,
        input: String,
        start: String.Index
    ) -> (character: Character, nextIndex: String.Index)? {
        guard ("0" ... "7").contains(first) else { return nil }
        var digits = String(first)
        var nextIndex = input.index(after: start)
        while digits.count < 3, nextIndex < input.endIndex {
            let ch = input[nextIndex]
            guard ("0" ... "7").contains(ch) else { break }
            digits.append(ch)
            nextIndex = input.index(after: nextIndex)
        }
        guard let scalar = UInt8(digits, radix: 8) else { return nil }
        let scalarValue = UnicodeScalar(scalar)
        return (Character(scalarValue), nextIndex)
    }

    /// Get untracked-file patches in one no-index Git process.
    func getUntrackedDiff(for files: [String], contextLines: Int, at repoURL: URL) async throws -> String {
        guard !files.isEmpty else { return "" }

        let fileManager = FileManager.default
        let batchRoot = fileManager.temporaryDirectory
            .appendingPathComponent("RepoPrompt-GitUntrackedDiff-\(UUID().uuidString)", isDirectory: true)
        let emptyRoot = batchRoot.appendingPathComponent("empty", isDirectory: true)
        let mirrorRoot = batchRoot.appendingPathComponent("mirror", isDirectory: true)
        try fileManager.createDirectory(at: emptyRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: mirrorRoot, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: batchRoot) }

        let standardizedRepo = repoURL.standardizedFileURL.path
        let repoPrefix = standardizedRepo.hasSuffix("/") ? standardizedRepo : standardizedRepo + "/"
        for file in files {
            let source = repoURL.appendingPathComponent(file).standardizedFileURL
            guard source.path.hasPrefix(repoPrefix) else {
                throw GitError(message: "untracked diff path escapes repository: \(file)")
            }
            let destination = mirrorRoot.appendingPathComponent(file)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: source, to: destination)
        }

        let args = [
            "diff", "--no-index", "--unified=\(contextLines)",
            "--no-ext-diff", "--no-textconv", "--color=never", "--", "../empty", "."
        ]
        let (stdout, stderr, exitCode) = try await runGit(
            args,
            at: mirrorRoot,
            requiresRepoContext: false,
            budgetRepoURL: repoURL
        )
        guard exitCode == 0 || exitCode == 1 else {
            throw GitError(message: "git diff --no-index failed: \(stderr)")
        }
        return Self.normalizeBatchedUntrackedDiffPaths(stdout)
    }

    nonisolated static func normalizeBatchedUntrackedDiffPaths(_ output: String) -> String {
        output.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let text = String(line)
            guard text.hasPrefix("diff --git ")
                || text.hasPrefix("--- ")
                || text.hasPrefix("+++ ")
                || text.hasPrefix("Binary files ")
            else { return text }
            return text
                .replacingOccurrences(of: "1/./", with: "a/")
                .replacingOccurrences(of: "2/./", with: "b/")
                .replacingOccurrences(of: "a/./", with: "a/")
                .replacingOccurrences(of: "b/./", with: "b/")
                .replacingOccurrences(of: "\"1/./", with: "\"a/")
                .replacingOccurrences(of: "\"2/./", with: "\"b/")
                .replacingOccurrences(of: "\"a/./", with: "\"a/")
                .replacingOccurrences(of: "\"b/./", with: "\"b/")
        }.joined(separator: "\n")
    }

    /// Get diff for specific files (all uncommitted changes - staged and unstaged)
    func getDiff(for files: [String]? = nil, at repoURL: URL) async throws -> String {
        var combined = ""
        if let files, !files.isEmpty {
            let maxChunk = 3000
            if files.count <= maxChunk {
                var args = ["diff", "--unified=3", "HEAD", "--"]
                args.append(contentsOf: files)
                let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL)
                guard exitCode == 0 || exitCode == 1 else {
                    throw GitError(message: "git diff failed: \(stderr)")
                }
                return stdout
            }
            for chunk in files.chunked(into: maxChunk) {
                var args = ["diff", "--unified=3", "HEAD", "--"]
                args.append(contentsOf: chunk)
                let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL)
                guard exitCode == 0 || exitCode == 1 else {
                    throw GitError(message: "git diff failed: \(stderr)")
                }
                if !stdout.isEmpty {
                    combined += stdout
                    if !combined.hasSuffix("\n") { combined += "\n" }
                }
            }
            return combined
        } else {
            let args = ["diff", "--unified=3", "HEAD"]
            let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL)
            guard exitCode == 0 || exitCode == 1 else {
                throw GitError(message: "git diff failed: \(stderr)")
            }
            return stdout
        }
    }

    func runDiff(
        argsPrefix: [String],
        contextLines: Int?,
        detectRenames: Bool,
        refArg: String?,
        paths: [String]?,
        at repoURL: URL
    ) async throws -> String {
        let data = try await runDiffData(
            argsPrefix: argsPrefix,
            contextLines: contextLines,
            detectRenames: detectRenames,
            refArg: refArg,
            paths: paths,
            legacyTextOutput: true,
            at: repoURL
        )
        return String(data: data, encoding: .utf8) ?? ""
    }

    func runDiffData(
        argsPrefix: [String],
        contextLines: Int?,
        detectRenames: Bool,
        refArg: String?,
        paths: [String]?,
        legacyTextOutput: Bool = false,
        at repoURL: URL
    ) async throws -> Data {
        if let refArg { try GitRevisionArgument.validate(refArg) }
        let maxChunk = 3000
        let pathspecByteLimit = 128 * 1024
        let cleanedPaths = (paths ?? []).filter { !$0.isEmpty }
        let pathspecBytes = cleanedPaths.reduce(0) { $0 + $1.lengthOfBytes(using: .utf8) + 1 }
        let usePathspec = !cleanedPaths.isEmpty && pathspecBytes >= pathspecByteLimit

        func baseArgs() -> [String] {
            var args = argsPrefix
            if let contextLines {
                args.append("--unified=\(contextLines)")
            }
            if detectRenames {
                args.append("-M")
            }
            args.append("--no-ext-diff")
            args.append("--color=never")
            return args
        }

        if usePathspec {
            do {
                var args = baseArgs()
                args.append(contentsOf: ["--pathspec-from-file=-", "--pathspec-file-nul"])
                if let refArg {
                    args.append(refArg)
                }
                let stdin = makePathspecStdinData(cleanedPaths)
                let (stdout, stderr, exitCode) = try await runGitData(args, at: repoURL, stdin: stdin)
                guard exitCode == 0 || exitCode == 1 else {
                    throw GitError(message: "git diff failed: \(String(decoding: stderr, as: UTF8.self))")
                }
                return legacyTextOutput ? Self.diffTextChunkBytes(stdout) : stdout
            } catch {
                if !shouldFallbackFromPathspecError(error) {
                    throw error
                }
            }
        }

        guard !cleanedPaths.isEmpty else {
            var args = baseArgs()
            if let refArg {
                args.append(refArg)
            }
            args.append("--")
            let (stdout, stderr, exitCode) = try await runGitData(args, at: repoURL)
            guard exitCode == 0 || exitCode == 1 else {
                throw GitError(message: "git diff failed: \(String(decoding: stderr, as: UTF8.self))")
            }
            return legacyTextOutput ? Self.diffTextChunkBytes(stdout) : stdout
        }

        if cleanedPaths.count <= maxChunk {
            var args = baseArgs()
            if let refArg {
                args.append(refArg)
            }
            args.append("--")
            args.append(contentsOf: cleanedPaths)
            let (stdout, stderr, exitCode) = try await runGitData(args, at: repoURL)
            guard exitCode == 0 || exitCode == 1 else {
                throw GitError(message: "git diff failed: \(String(decoding: stderr, as: UTF8.self))")
            }
            return legacyTextOutput ? Self.diffTextChunkBytes(stdout) : stdout
        }

        var combined = Data()
        for chunk in cleanedPaths.chunked(into: maxChunk) {
            var args = baseArgs()
            if let refArg {
                args.append(refArg)
            }
            args.append("--")
            args.append(contentsOf: chunk)
            let (stdout, stderr, exitCode) = try await runGitData(args, at: repoURL)
            guard exitCode == 0 || exitCode == 1 else {
                throw GitError(message: "git diff failed: \(String(decoding: stderr, as: UTF8.self))")
            }
            Self.appendDiffChunk(stdout, to: &combined, legacyTextOutput: legacyTextOutput)
        }
        return combined
    }

    nonisolated static func diffTextChunkBytes(_ output: Data) -> Data {
        // Preserve the existing text API's per-invocation UTF-8 export behavior.
        Data((String(data: output, encoding: .utf8) ?? "").utf8)
    }

    nonisolated static func appendDiffChunk(
        _ output: Data,
        to combined: inout Data,
        legacyTextOutput: Bool
    ) {
        let chunk = legacyTextOutput ? diffTextChunkBytes(output) : output
        guard !chunk.isEmpty else { return }
        combined.append(chunk)
        if legacyTextOutput, combined.last != 10 { combined.append(10) }
    }

    func getDiffUncommitted(
        base: String,
        paths: [String]?,
        contextLines: Int,
        detectRenames: Bool,
        at repoURL: URL
    ) async throws -> String {
        try await runDiff(
            argsPrefix: ["diff"],
            contextLines: contextLines,
            detectRenames: detectRenames,
            refArg: base,
            paths: paths,
            at: repoURL
        )
    }

    func getDiffUncommittedMergeBase(
        base: String,
        paths: [String]?,
        contextLines: Int,
        detectRenames: Bool,
        at repoURL: URL
    ) async throws -> String {
        try await runDiff(
            argsPrefix: ["diff", "--merge-base"],
            contextLines: contextLines,
            detectRenames: detectRenames,
            refArg: base,
            paths: paths,
            at: repoURL
        )
    }

    func getDiffStaged(
        base: String,
        paths: [String]?,
        contextLines: Int,
        detectRenames: Bool,
        at repoURL: URL
    ) async throws -> String {
        try await runDiff(
            argsPrefix: ["diff", "--cached"],
            contextLines: contextLines,
            detectRenames: detectRenames,
            refArg: base,
            paths: paths,
            at: repoURL
        )
    }

    func getDiffStagedMergeBase(
        base: String,
        paths: [String]?,
        contextLines: Int,
        detectRenames: Bool,
        at repoURL: URL
    ) async throws -> String {
        try await runDiff(
            argsPrefix: ["diff", "--cached", "--merge-base"],
            contextLines: contextLines,
            detectRenames: detectRenames,
            refArg: base,
            paths: paths,
            at: repoURL
        )
    }

    func getDiffUnstaged(
        paths: [String]?,
        contextLines: Int,
        detectRenames: Bool,
        at repoURL: URL
    ) async throws -> String {
        try await runDiff(
            argsPrefix: ["diff"],
            contextLines: contextLines,
            detectRenames: detectRenames,
            refArg: nil,
            paths: paths,
            at: repoURL
        )
    }

    func getDiffRevspec(
        _ revspec: String,
        paths: [String]?,
        contextLines: Int,
        detectRenames: Bool,
        at repoURL: URL
    ) async throws -> String {
        try await runDiff(
            argsPrefix: ["diff"],
            contextLines: contextLines,
            detectRenames: detectRenames,
            refArg: revspec,
            paths: paths,
            at: repoURL
        )
    }

    /// Get diff for specific files with error handling per file
    /// Returns tuple of (combinedDiff, failedFiles)
    func getDiffWithFailures(for files: [String], at repoURL: URL) async -> (String, [String]) {
        var combinedDiff = ""
        var failedFiles: [String] = []

        // Try to get diff for all files at once first
        do {
            let diff = try await getDiff(for: files, at: repoURL)
            return (diff, [])
        } catch {
            // If batch diff fails, try each file individually
            for file in files {
                do {
                    let fileDiff = try await getDiff(for: [file], at: repoURL)
                    if !fileDiff.isEmpty {
                        combinedDiff += fileDiff
                        if !combinedDiff.hasSuffix("\n") {
                            combinedDiff += "\n"
                        }
                    }
                } catch {
                    failedFiles.append(file)
                }
            }
        }

        return (combinedDiff, failedFiles)
    }

    /// Get list of local branches with last commit dates
    func getLocalBranches(at repoURL: URL, limit: Int? = nil) async throws -> [Branch] {
        var arguments = [
            "for-each-ref",
            "--sort=-committerdate",
            "--format=%(refname:short)%09%(committerdate:iso8601)%09%(HEAD)"
        ]
        if let limit {
            arguments.append("--count=\(max(0, limit))")
        }
        arguments.append("refs/heads")

        let (stdout, stderr, exitCode) = try await runGit(
            arguments,
            at: repoURL
        )

        guard exitCode == 0 else {
            throw GitError(message: "git for-each-ref failed: \(stderr)")
        }

        return parseBranchOutputWithDates(stdout)
    }

    func gitBranchSwitchOptions(at repoURL: URL) async throws -> GitBranchSwitchOptions {
        let branches = try await getLocalBranches(at: repoURL)
        let currentBranch = try await currentBranchOrNil(at: repoURL)
        let currentHead = try await getHeadSHA(at: repoURL)
        let worktreeOccupancy = try await branchWorktreeOccupancyByBranchName(excludingCurrentCheckoutAt: repoURL)
        return GitBranchSwitchOptions(
            rootPath: repoURL.standardizedFileURL.path,
            repoRootPath: repoURL.standardizedFileURL.path,
            currentBranch: currentBranch,
            currentHead: currentHead,
            isDetached: currentBranch == nil,
            branches: branches.map { branch in
                VCSBranch(
                    name: branch.name,
                    isCurrent: branch.name == currentBranch || branch.isCurrent,
                    lastCommitDate: branch.lastCommitDate,
                    checkedOutWorktree: worktreeOccupancy[branch.name]
                )
            }
        )
    }

    func preflightGitBranchSwitch(branchName: String, at repoURL: URL) async throws -> GitBranchSwitchPreflight {
        try Self.validateLocalBranchName(branchName)
        try await requireLocalBranch(branchName, at: repoURL)
        try await requireBranchNotCheckedOutInAnotherWorktree(branchName, at: repoURL)
        let currentBranch = try await currentBranchOrNil(at: repoURL)
        let currentHead = try await getHeadSHA(at: repoURL)
        async let dirtyFilesTask = getUncommittedFiles(at: repoURL)
        async let mergeStateTask = inspectMergeState(at: repoURL)
        let dirtyFiles = try await dirtyFilesTask
        let mergeState = try await mergeStateTask
        var warnings: [GitBranchSwitchPreflightWarning] = []
        if currentBranch == nil {
            warnings.append(.detachedHead)
        }
        if !dirtyFiles.isEmpty {
            warnings.append(.uncommittedChanges)
        }
        if mergeState.inProgress {
            warnings.append(.mergeInProgress)
        }
        return GitBranchSwitchPreflight(
            rootPath: repoURL.standardizedFileURL.path,
            repoRootPath: repoURL.standardizedFileURL.path,
            targetBranch: branchName,
            currentBranch: currentBranch,
            currentHead: currentHead,
            isCurrentBranch: currentBranch == branchName,
            warnings: warnings
        )
    }

    func switchGitBranch(_ request: GitBranchSwitchRequest, at repoURL: URL) async throws -> GitBranchSwitchResult {
        let mutationKey = getLayout(for: repoURL)?.commonDir.standardizedFileURL.path
            ?? repoURL.standardizedFileURL.path

        return try await worktreeMutationCoordinator.withLock(key: mutationKey) { [weak self] in
            guard let self else {
                throw GitBranchSwitchError.unavailable("git service was released before branch switching")
            }
            try Self.validateLocalBranchName(request.branchName)
            try await requireLocalBranch(request.branchName, at: repoURL)

            let previousBranch = try await currentBranchOrNil(at: repoURL)
            let previousHead = try await getHeadSHA(at: repoURL)
            try Self.validateExpectedCheckout(
                expectedBranch: request.expectedCurrentBranch,
                expectedHead: request.expectedCurrentHead,
                actualBranch: previousBranch,
                actualHead: previousHead
            )
            if previousBranch == request.branchName {
                return GitBranchSwitchResult(
                    rootPath: repoURL.standardizedFileURL.path,
                    repoRootPath: repoURL.standardizedFileURL.path,
                    previousBranch: previousBranch,
                    previousHead: previousHead,
                    newBranch: request.branchName,
                    newHead: previousHead,
                    didSwitch: false
                )
            }

            try await requireBranchNotCheckedOutInAnotherWorktree(request.branchName, at: repoURL)

            return try await withWorkspaceAuthorityMutation(at: repoURL, kind: .branchSwitch) {
                let switchResult = try await self.runGit(["switch", "--no-guess", request.branchName], at: repoURL)
                if switchResult.2 != 0 {
                    if Self.shouldFallbackFromGitSwitchError(switchResult.1) {
                        let checkoutResult = try await self.runGit(["checkout", request.branchName], at: repoURL)
                        guard checkoutResult.2 == 0 else {
                            throw GitBranchSwitchError.gitRefused("git checkout failed: \(checkoutResult.1)")
                        }
                    } else {
                        throw GitBranchSwitchError.gitRefused("git switch failed: \(switchResult.1)")
                    }
                }

                let newBranch = try await self.currentBranchOrNil(at: repoURL)
                let newHead = try await self.getHeadSHA(at: repoURL)
                guard newBranch == request.branchName else {
                    throw GitBranchSwitchError.gitRefused("Git reported success, but the checkout is now on \(newBranch ?? "detached HEAD") instead of \(request.branchName).")
                }
                return GitBranchSwitchResult(
                    rootPath: repoURL.standardizedFileURL.path,
                    repoRootPath: repoURL.standardizedFileURL.path,
                    previousBranch: previousBranch,
                    previousHead: previousHead,
                    newBranch: request.branchName,
                    newHead: newHead,
                    didSwitch: true
                )
            }
        }
    }

    func currentBranchOrNil(at repoURL: URL) async throws -> String? {
        let branch = try await getCurrentBranch(at: repoURL).trimmingCharacters(in: .whitespacesAndNewlines)
        return branch.isEmpty || branch == "HEAD" ? nil : branch
    }

    static func validateLocalBranchName(_ branchName: String) throws {
        let trimmed = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == branchName,
              !branchName.isEmpty,
              !branchName.hasPrefix("-"),
              !branchName.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
        else {
            throw GitBranchSwitchError.invalidBranchName(branchName)
        }
    }

    func requireLocalBranch(_ branchName: String, at repoURL: URL) async throws {
        let (_, _, exitCode) = try await runGit(
            ["show-ref", "--verify", "--quiet", "refs/heads/\(branchName)"],
            at: repoURL
        )
        guard exitCode == 0 else {
            throw GitBranchSwitchError.branchNotLocal(branchName)
        }
    }

    func branchWorktreeOccupancyByBranchName(
        excludingCurrentCheckoutAt repoURL: URL
    ) async throws -> [String: VCSBranchWorktreeOccupancy] {
        let worktrees = try await listWorktrees(at: repoURL)
        var result: [String: VCSBranchWorktreeOccupancy] = [:]

        for descriptor in worktrees {
            guard let branch = descriptor.branch?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !branch.isEmpty,
                  !descriptor.isDetached,
                  !descriptor.isCurrent
            else { continue }

            result[branch] = VCSBranchWorktreeOccupancy(
                worktreePath: descriptor.path,
                worktreeName: descriptor.name,
                worktreeID: descriptor.worktreeID
            )
        }

        return result
    }

    func requireBranchNotCheckedOutInAnotherWorktree(_ branchName: String, at repoURL: URL) async throws {
        let worktreeOccupancy = try await branchWorktreeOccupancyByBranchName(excludingCurrentCheckoutAt: repoURL)
        guard let occupied = worktreeOccupancy[branchName] else { return }
        throw GitBranchSwitchError.branchCheckedOutInWorktree(
            branch: branchName,
            worktreePath: occupied.worktreePath,
            worktreeName: occupied.worktreeName
        )
    }

    static func validateExpectedCheckout(
        expectedBranch: String?,
        expectedHead: String?,
        actualBranch: String?,
        actualHead: String
    ) throws {
        if let expectedBranch, expectedBranch != actualBranch {
            throw GitBranchSwitchError.staleCheckout(
                expectedBranch: expectedBranch,
                actualBranch: actualBranch,
                expectedHead: expectedHead,
                actualHead: actualHead
            )
        }
        if let expectedHead, expectedHead != actualHead {
            throw GitBranchSwitchError.staleCheckout(
                expectedBranch: expectedBranch,
                actualBranch: actualBranch,
                expectedHead: expectedHead,
                actualHead: actualHead
            )
        }
    }

    static func shouldFallbackFromGitSwitchError(_ stderr: String) -> Bool {
        let lowercased = stderr.lowercased()
        return lowercased.contains("'switch' is not a git command")
            || lowercased.contains("unknown command 'switch'")
            || lowercased.contains("unknown subcommand: switch")
    }

    /// Get list of remote branches with last commit dates, sorted by most recent
    /// Filters out symbolic HEAD refs (e.g., origin/HEAD)
    func getRemoteBranches(at repoURL: URL, limit: Int = 10) async throws -> [Branch] {
        let (stdout, stderr, exitCode) = try await runGit(
            ["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)%09%(committerdate:iso8601)", "refs/remotes", "--count=\(limit + 5)"],
            at: repoURL
        )

        guard exitCode == 0 else {
            throw GitError(message: "git for-each-ref failed: \(stderr)")
        }

        // Parse and filter out HEAD symbolic refs (e.g., origin/HEAD)
        // Reuse parseBranchOutputWithDates since it handles 2-field format (name + date)
        let branches = parseBranchOutputWithDates(stdout)
            .filter { !$0.name.hasSuffix("/HEAD") }

        // Return only up to limit after filtering
        return Array(branches.prefix(limit))
    }

    /// Fetch updates from all remotes
    /// Updates local tracking refs (e.g., origin/main) to match remote state
    func fetch(at repoURL: URL) async throws {
        try await withWorkspaceAuthorityMutation(at: repoURL, kind: .fetch) {
            let (_, stderr, exitCode) = try await runGit(
                ["fetch", "--all", "--prune"],
                at: repoURL
            )

            guard exitCode == 0 else {
                throw GitError(message: "git fetch failed: \(stderr)")
            }
        }
    }

    /// Check if a given ref name exists under refs/remotes.
    func hasRemoteTrackingRef(named refName: String, at repoURL: URL) async -> Bool {
        let ref = "refs/remotes/\(refName)"
        do {
            let (_, _, exitCode) = try await runGit(
                ["show-ref", "--verify", "--quiet", ref],
                at: repoURL
            )
            return exitCode == 0
        } catch {
            return false
        }
    }

    /// Get recent tags sorted by commit date
    func getTags(at repoURL: URL, limit: Int = 10) async throws -> [Tag] {
        // Get tags with their commit dates using for-each-ref
        let (stdout, stderr, exitCode) = try await runGit(
            ["for-each-ref", "--sort=-committerdate", "--format=%(refname:short)%09%(committerdate:iso8601)", "refs/tags", "--count=\(limit)"],
            at: repoURL
        )

        guard exitCode == 0 else {
            throw GitError(message: "git for-each-ref failed: \(stderr)")
        }

        return parseTagOutputWithDates(stdout)
    }

    /// Get current branch name
    func getCurrentBranch(at repoURL: URL) async throws -> String {
        // Try the symbolic-ref command first (more reliable)
        let (stdout, stderr, exitCode) = try await runGit(
            ["symbolic-ref", "--short", "HEAD"],
            at: repoURL
        )

        if exitCode == 0 {
            return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Fallback to branch --show-current
        let (stdout2, stderr2, exitCode2) = try await runGit(
            ["branch", "--show-current"],
            at: repoURL
        )

        if exitCode2 == 0 {
            return stdout2.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Final fallback to rev-parse
        let (stdout3, stderr3, exitCode3) = try await runGit(
            ["rev-parse", "--abbrev-ref", "HEAD"],
            at: repoURL
        )

        guard exitCode3 == 0 else {
            throw GitError(message: "All git branch commands failed. symbolic-ref: \(stderr), branch: \(stderr2), rev-parse: \(stderr3)")
        }

        return stdout3.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Get list of changed files with per-file additions / deletions statistics
    /// Get changed files with statistics, including untracked files
    /// - Parameters:
    ///   - base: Comparison baseline (`.head` or `.branch("main")`)
    ///   - repoURL: URL of the repository root
    /// - Returns: Array of `UncommittedFile` including tracked changes and untracked files
    func getChangedFilesStats(
        relativeTo base: CompareBase,
        at repoURL: URL
    ) async throws -> [UncommittedFile] {
        // Build argument lists ---------------------------------------------------
        let reference: [String] = switch base {
        case .head: ["HEAD"]
        case let .branch(ref): [ref]
        }

        for ref in reference {
            try GitRevisionArgument.validate(ref)
        }
        try await requireCompleteWorkingTreeInspection(at: repoURL)
        let numstatArgs = ["diff"] + reference + ["--numstat", "-z"]
        let nameStatusArgs = ["diff"] + reference + ["--name-status", "-z"]

        // Run all commands in parallel -----------------------------------------
        async let numstatResult = runGitData(numstatArgs, at: repoURL)
        async let nameStatResult = runGitData(nameStatusArgs, at: repoURL)
        async let untrackedResult = runGitData(["ls-files", "--others", "--exclude-standard", "-z"], at: repoURL)

        let (numOut, numErr, numExit) = try await numstatResult
        guard numExit == 0 || numExit == 1 else {
            throw GitError(message: "git diff --numstat failed: \(String(decoding: numErr, as: UTF8.self))")
        }

        let (nameOut, nameErr, nameExit) = try await nameStatResult
        guard nameExit == 0 || nameExit == 1 else {
            throw GitError(message: "git diff --name-status failed: \(String(decoding: nameErr, as: UTF8.self))")
        }

        let (untrackedOut, _, untrackedExit) = try await untrackedResult
        guard untrackedExit == 0 else {
            throw GitError(message: "git ls-files failed")
        }

        // Parse outputs ----------------------------------------------------------
        let (statsMap, statusMap) = try MCPToolWorkCountDiagnostics.measureGitParse {
            try (parseNumstatOutput(numOut), parseNameStatusOutput(nameOut))
        }

        // Merge into unified results --------------------------------------------
        var results: [UncommittedFile] = []
        let allPaths = Set(statsMap.keys).union(statusMap.keys)

        for path in allPaths {
            let status = statusMap[path] ?? "M"
            let tuple = statsMap[path]
            let additions = tuple?.0
            let deletions = tuple?.1
            try results.append(
                UncommittedFile(
                    path: path.utf8String(),
                    status: status,
                    additions: additions,
                    deletions: deletions
                )
            )
        }

        // Add untracked files ----------------------------------------------------
        let untrackedFiles = try GitDiffMachineRecords.paths(untrackedOut).map { try $0.utf8String() }

        pruneUntrackedStats(at: repoURL, paths: Set(untrackedFiles))
        for path in untrackedFiles {
            // Only add if not already in the results (avoid duplicates)
            if try !allPaths.contains(GitDiffPath(bytes: Data(path.utf8))) {
                let stats = untrackedLineStats(for: path, repoURL: repoURL)
                results.append(
                    UncommittedFile(
                        path: path,
                        status: "??",
                        additions: stats.additions,
                        deletions: stats.deletions
                    )
                )
            }
        }

        // Stable, human-friendly order
        let keyed = results.map { file in
            (lower: file.path.lowercased(), original: file.path, file: file)
        }
        return keyed.sorted { lhs, rhs in
            if lhs.lower != rhs.lower {
                return lhs.lower < rhs.lower
            }
            return lhs.original < rhs.original
        }.map(\.file)
    }

    enum DiffStatKind {
        case numstat
        case nameStatus
    }

    func diffArgs(
        for compare: GitDiffCompareSpec,
        kind: DiffStatKind
    ) -> (argsPrefix: [String], refArg: String?) {
        var argsPrefix = ["diff"]
        switch compare {
        case .staged:
            argsPrefix.append("--cached")
        case .stagedMergeBase:
            argsPrefix.append("--cached")
            argsPrefix.append("--merge-base")
        case .uncommittedMergeBase:
            argsPrefix.append("--merge-base")
        default:
            break
        }
        switch kind {
        case .numstat:
            argsPrefix.append(contentsOf: ["--numstat", "-z"])
        case .nameStatus:
            argsPrefix.append(contentsOf: ["--name-status", "-z"])
        }

        let refArg: String? = switch compare {
        case let .uncommitted(base):
            base
        case let .uncommittedMergeBase(base):
            base
        case let .staged(base):
            base
        case let .stagedMergeBase(base):
            base
        case .unstaged:
            nil
        case let .revspec(revspec):
            revspec
        }
        return (argsPrefix, refArg)
    }

    func getDiffNumstat(
        compare: GitDiffCompareSpec,
        detectRenames: Bool = false,
        paths: [String]? = nil,
        at repoURL: URL
    ) async throws -> Data {
        let (argsPrefix, refArg) = diffArgs(for: compare, kind: .numstat)
        return try await runDiffData(
            argsPrefix: argsPrefix,
            contextLines: nil,
            detectRenames: detectRenames,
            refArg: refArg,
            paths: paths,
            at: repoURL
        )
    }

    func getDiffNameStatus(
        compare: GitDiffCompareSpec,
        detectRenames: Bool = false,
        paths: [String]? = nil,
        at repoURL: URL
    ) async throws -> Data {
        let (argsPrefix, refArg) = diffArgs(for: compare, kind: .nameStatus)
        return try await runDiffData(
            argsPrefix: argsPrefix,
            contextLines: nil,
            detectRenames: detectRenames,
            refArg: refArg,
            paths: paths,
            at: repoURL
        )
    }

    func getChangedFilesStats(
        compare: GitDiffCompareSpec,
        includeUntrackedWhenApplicable: Bool,
        detectRenames: Bool = false,
        paths: [String]? = nil,
        at repoURL: URL
    ) async throws -> [UncommittedFile] {
        try compare.validateRevisionArgument()
        if let paths, paths.isEmpty { return [] }
        switch compare {
        case .uncommitted, .uncommittedMergeBase, .unstaged:
            try await requireCompleteWorkingTreeInspection(at: repoURL)
        case .staged, .stagedMergeBase, .revspec:
            break
        }
        let includeUntracked = includeUntrackedWhenApplicable && {
            switch compare {
            case .uncommitted, .uncommittedMergeBase, .unstaged:
                true
            case .staged, .stagedMergeBase, .revspec:
                false
            }
        }()

        async let numOutTask = getDiffNumstat(compare: compare, detectRenames: detectRenames, paths: paths, at: repoURL)
        async let nameOutTask = getDiffNameStatus(compare: compare, detectRenames: detectRenames, paths: paths, at: repoURL)
        async let untrackedFilesTask = includeUntracked ? getUntrackedPaths(paths: paths, at: repoURL) : []
        let (numOut, nameOut, untrackedFiles) = try await (numOutTask, nameOutTask, untrackedFilesTask)
        let (statsMap, statusMap) = try MCPToolWorkCountDiagnostics.measureGitParse {
            try (parseNumstatOutput(numOut), parseNameStatusOutput(nameOut))
        }

        var results: [UncommittedFile] = []
        let allPaths = Set(statsMap.keys).union(statusMap.keys)

        for path in allPaths {
            let status = statusMap[path] ?? "M"
            let tuple = statsMap[path]
            let additions = tuple?.0
            let deletions = tuple?.1
            try results.append(
                UncommittedFile(
                    path: path.utf8String(),
                    status: status,
                    additions: additions,
                    deletions: deletions
                )
            )
        }

        if includeUntracked {
            // A path-scoped listing cannot evict entries outside its pathspec.
            pruneUntrackedStats(at: repoURL, paths: paths == nil ? Set(untrackedFiles) : nil)
            for path in untrackedFiles {
                if try !allPaths.contains(GitDiffPath(bytes: Data(path.utf8))) {
                    let stats = untrackedLineStats(for: path, repoURL: repoURL)
                    results.append(
                        UncommittedFile(
                            path: path,
                            status: "??",
                            additions: stats.additions,
                            deletions: stats.deletions
                        )
                    )
                }
            }
        }

        let keyed = results.map { file in
            (lower: file.path.lowercased(), original: file.path, file: file)
        }
        return keyed.sorted { lhs, rhs in
            if lhs.lower != rhs.lower {
                return lhs.lower < rhs.lower
            }
            return lhs.original < rhs.original
        }.map(\.file)
    }

    func getUntrackedPaths(paths: [String]?, at repoURL: URL) async throws -> [String] {
        if let paths, paths.isEmpty { return [] }
        var args = ["ls-files", "--others", "--exclude-standard", "-z"]
        if let paths {
            args.append("--")
            args.append(contentsOf: paths)
        }
        let (stdout, stderr, exitCode) = try await runGitData(
            args,
            at: repoURL
        )
        guard exitCode == 0 else {
            throw GitError(message: "git ls-files failed: \(String(decoding: stderr, as: UTF8.self))")
        }
        return try GitDiffMachineRecords.paths(stdout).map { try $0.utf8String() }
    }

    func getCommitGraph(maxLines: Int, at repoURL: URL) async throws -> String {
        let args = ["log", "--graph", "--decorate", "--oneline", "--color=never", "-n", "\(maxLines)"]
        let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL)
        guard exitCode == 0 else {
            throw GitError(message: "git log failed: \(stderr)")
        }
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Return how many commits the current HEAD is ahead/behind the given branch.
    /// Positive `ahead` means local commits not in *branch*,
    /// positive `behind` means commits present in *branch* but not in HEAD.
    func getAheadBehind(
        vs branch: String,
        at repoURL: URL
    ) async throws -> (ahead: Int, behind: Int) {
        let args = ["rev-list", "--left-right", "--count", "\(branch)...HEAD"]
        let (stdout, stderr, exit) = try await runGit(args, at: repoURL)
        guard exit == 0 else {
            throw GitError(message: "git rev-list failed: \(stderr)")
        }
        let parts = stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\t")
            .map(String.init)
        guard parts.count == 2,
              let behind = Int(parts[0]),
              let ahead = Int(parts[1])
        else {
            throw GitError(message: "Unexpected rev-list output: \(stdout)")
        }
        return (ahead: ahead, behind: behind)
    }

    // MARK: - Unified Git Tool Support

    /// Get the upstream tracking branch for the current branch.
    /// Returns nil if no upstream is set.
    func getUpstreamRef(at repoURL: URL) async throws -> String? {
        let args = ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"]
        let (stdout, _, exitCode) = try await runGit(args, at: repoURL)
        guard exitCode == 0 else {
            return nil // No upstream configured
        }
        let result = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    /// Structured working directory status.
    struct WorkingStatus: Equatable {
        let staged: [String]
        let modified: [String]
        let untracked: [String]
    }

    struct RepositoryStatus: Equatable {
        let branch: String?
        let headID: String?
        let upstream: String?
        let ahead: Int?
        let behind: Int?
        let workingStatus: WorkingStatus
    }

    func requireCompleteWorkingTreeInspection(at repoURL: URL) async throws {
        // The passive status fence suppresses Git's recursive submodule status:
        // children have independent executable configuration that has not been
        // validated. Never interpret that deliberately partial view as clean.
        // Index metadata is safe to read without entering those repositories.
        let (index, indexError, indexExit) = try await runGitData(["ls-files", "--stage", "-z", "--", ":/"], at: repoURL)
        guard indexExit == 0 else { throw GitError(message: "Could not determine status completeness: \(String(decoding: indexError, as: UTF8.self))") }
        if index.split(separator: 0).contains(where: { $0.starts(with: "160000 ".utf8) }) {
            throw GitError(message: "Working-tree status is incomplete: tracked submodules cannot be safely inspected by passive Git reads. Cleanliness is unknown; inspect submodules with Git outside RepoPrompt before merging. RepoPrompt cannot approve a worktree merge from this partial status.")
        }
    }

    /// Read branch metadata and working-tree state from one porcelain-v2 snapshot.
    func getRepositoryStatus(at repoURL: URL) async throws -> RepositoryStatus {
        try await requireCompleteWorkingTreeInspection(at: repoURL)
        let args = ["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all"]
        let (stdout, stderr, exitCode) = try await runGit(args, at: repoURL)
        guard exitCode == 0 else {
            throw GitError(message: "git status --porcelain=v2 failed: \(stderr)")
        }
        let parsed = try MCPToolWorkCountDiagnostics.measureGitParse {
            try GitStatusPorcelainV2Parser.parse(stdout)
        }
        return RepositoryStatus(
            branch: parsed.branch,
            headID: parsed.headID,
            upstream: parsed.upstream,
            ahead: parsed.ahead,
            behind: parsed.behind,
            workingStatus: WorkingStatus(
                staged: parsed.staged,
                modified: parsed.modified,
                untracked: parsed.untracked
            )
        )
    }

    /// Compatibility wrapper for callers that only need working-tree paths.
    func getWorkingStatus(at repoURL: URL) async throws -> WorkingStatus {
        try await getRepositoryStatus(at: repoURL).workingStatus
    }

    // MARK: - Git Blob Identity Shadow Plumbing

    // Resolve the actual repository layout for a loaded root, including roots that are
    // subdirectories of a checkout. The shared `commonDir` remains authoritative for
    // object-store identity while `gitDir` owns this worktree's index.
}
