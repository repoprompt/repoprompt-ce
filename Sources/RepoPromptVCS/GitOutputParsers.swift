import Foundation

package extension VCSWorkingStatus {
    var isClean: Bool {
        staged.isEmpty && modified.isEmpty && untracked.isEmpty
    }

    var changedPaths: [String] {
        Array(Set(staged + modified + untracked)).sorted()
    }
}

package enum GitOutputParsers {
    // MARK: - Blob Identity & Configuration Parsers

    package static func validateGitBlobPathBatch(_ paths: [String]) throws {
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

    package static func parseGitBlobObjectFormat(_ stdout: String) throws -> GitObjectFormat {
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

    package static func parseGitBlobObjectSize(_ stdout: String) throws -> UInt64 {
        let value = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              value.utf8.allSatisfy({ (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) }),
              let size = UInt64(value)
        else {
            throw GitBlobObjectReadError.malformedSize
        }
        return size
    }

    package static func parseGitBlobIndexEntries(
        _ stdout: String,
        requestedPaths: Set<String>
    ) throws -> [GitBlobIndexEntry] {
        try stdout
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
                guard requestedPaths.contains(path) else { return nil }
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

    package static func parseGitBlobAttributes(
        _ stdout: String,
        repositoryRelativePaths: [String],
        byteLimit: Int
    ) throws -> [String: GitBlobPathAttributes] {
        let relevantAttributes = ["text", "eol", "filter", "ident", "working-tree-encoding"]
        let relevantAttributeSet = Set(relevantAttributes)
        guard stdout.utf8.count <= byteLimit else {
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

    package static func parseGitBlobFilterDrivers(_ stdout: String) throws -> [String: String] {
        var drivers: [String: String] = [:]
        for record in stdout.split(separator: "\0", omittingEmptySubsequences: true) {
            let value = String(record)
            guard let separator = value.firstIndex(where: { $0 == "\n" || $0 == " " }) else {
                throw GitBlobIdentityError.malformedGitOutput("invalid filter configuration record")
            }
            drivers[String(value[..<separator]).lowercased()] = String(value[value.index(after: separator)...])
        }
        return drivers
    }

    package static func parseGitBlobCheckoutConfiguration(_ stdout: String) throws -> GitBlobCheckoutConfiguration {
        var coreAutoCRLF: String?
        var coreEOL: String?
        var drivers: [String: String] = [:]
        for record in stdout.split(separator: "\0", omittingEmptySubsequences: true) {
            let entry = String(record)
            let key: String
            let rawValue: String?
            if let separator = entry.firstIndex(where: { $0 == "\n" || $0 == " " }) {
                key = String(entry[..<separator]).lowercased()
                rawValue = String(entry[entry.index(after: separator)...])
            } else {
                key = entry.lowercased()
                rawValue = nil
            }
            if key == "core.autocrlf" {
                let normalized = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                coreAutoCRLF = normalized?.isEmpty == false ? normalized : nil
            } else if key == "core.eol" {
                let normalized = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                coreEOL = normalized?.isEmpty == false ? normalized : nil
            } else if key.hasPrefix("filter.") {
                guard let rawValue else {
                    throw GitBlobIdentityError.malformedGitOutput("invalid filter configuration record")
                }
                drivers[key] = rawValue
            }
        }
        return GitBlobCheckoutConfiguration(
            coreAutoCRLF: coreAutoCRLF,
            coreEOL: coreEOL,
            filterDriverConfiguration: drivers
        )
    }

    package static func parseGitBooleanConfig(_ rawValue: String?) throws -> Bool {
        guard let value = rawValue?.lowercased() else { return false }
        switch value {
        case "true", "yes", "on", "1": return true
        case "false", "no", "off", "0": return false
        default:
            throw GitBlobIdentityError.malformedGitOutput("invalid boolean Git configuration")
        }
    }

    // MARK: - Log, Commit, and Blame Parsers

    package static func parseLogSummaries(_ output: String) -> [VCSCommitSummary] {
        var results: [VCSCommitSummary] = []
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

            results.append(VCSCommitSummary(
                id: sha,
                shortID: shortSHA,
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

    package static func parseCommitInfo(_ stdout: String) throws -> VCSCommitInfo {
        let parts = stdout.split(separator: "\t", maxSplits: 4).map(String.init)
        guard parts.count >= 5 else {
            throw GitError(message: "Unexpected git show output format")
        }

        return VCSCommitInfo(
            id: parts[0],
            shortID: parts[1],
            author: parts[2],
            dateISO: parts[3],
            message: parts[4].trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    package static func parseBlameOutput(_ output: String) -> [VCSBlameLine] {
        var results: [VCSBlameLine] = []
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
                    results.append(VCSBlameLine(
                        line: lineNum,
                        id: String(sha.prefix(7)),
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

    // MARK: - Status, Branch, Tag, and Diff-Stat Parsers

    package static func parseStatusOutput(_ output: String) -> [VCSUncommittedFile] {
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

                return VCSUncommittedFile(path: path, status: status)
            }
    }

    package static func changedPathsFromPorcelainZ(_ data: Data) -> [String] {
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

            let status = entry.prefix(2)
            let path = String(entry.dropFirst(3))
            if !path.isEmpty {
                paths.append(path)
            }

            // Porcelain -z lists the rename or copy destination first, then the source.
            let hasSourcePath = status.contains("R") || status.contains("C")
            i += hasSourcePath ? 2 : 1
        }

        return paths
    }

    package enum DiffStatKind {
        case numstat
        case nameStatus
    }

    package static func diffStatArguments(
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

    package static func makePathspecStdinData(_ files: [String]) -> Data {
        var data = Data()
        for path in files {
            if let encoded = path.data(using: .utf8) {
                data.append(encoded)
            }
            data.append(0)
        }
        return data
    }

    package static func shouldFallbackFromPathspecError(_ error: Error) -> Bool {
        guard let gitError = error as? GitError else { return false }
        let message = gitError.message.lowercased()
        return message.contains("unknown option") || message.contains("pathspec-from-file")
    }

    package static func parseBranchOutputWithDates(_ output: String) -> [VCSBranch] {
        output
            .split(separator: "\n")
            .compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 2).map(String.init)
                guard parts.count >= 2 else { return nil }

                let name = parts[0]
                let dateString = parts[1]
                let isCurrent = parts.count > 2 && parts[2] == "*"
                let date = parseGitDate(dateString)

                return VCSBranch(name: name, isCurrent: isCurrent, lastCommitDate: date)
            }
    }

    package static func parseTagOutputWithDates(_ output: String) -> [VCSTag] {
        output
            .split(separator: "\n")
            .compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                guard !parts.isEmpty else { return nil }

                let name = parts[0]
                let date = parts.count > 1 ? parseGitDate(parts[1]) : nil

                return VCSTag(name: name, commitDate: date)
            }
    }

    /// Accept both Git's "yyyy-MM-dd HH:mm:ss Z" (e.g. "+0000") and RFC3339
    private static let gitDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return df
    }()

    private static let rfc3339Formatter: ISO8601DateFormatter = {
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime, .withSpaceBetweenDateAndTime]
        return df
    }()

    package static func parseGitDate(_ s: String) -> Date? {
        if let d = gitDateFormatter.date(from: s) { return d }
        return rfc3339Formatter.date(from: s)
    }

    /// Decode NUL-framed machine output and join on exact bytes, never pretty-text spelling.
    package static func parseNumstatOutput(_ output: Data) throws -> [GitDiffPath: (Int?, Int?)] {
        var map: [GitDiffPath: (Int?, Int?)] = [:]
        for record in try GitDiffMachineRecords.numstat(output) {
            map[record.path] = (record.additions, record.deletions)
        }
        return map
    }

    package static func parseNameStatusOutput(_ output: Data) throws -> [GitDiffPath: String] {
        var map: [GitDiffPath: String] = [:]
        for record in try GitDiffMachineRecords.nameStatus(output) {
            map[record.path] = String(record.status.prefix(1))
        }
        return map
    }

    package static func parseAheadBehind(_ stdout: String) throws -> (ahead: Int, behind: Int) {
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

    // MARK: - Diff Chunk & Merge-Tree Parsers

    package static func diffTextChunkBytes(_ output: Data) -> Data {
        // Preserve the existing text API's per-invocation UTF-8 export behavior.
        Data((String(data: output, encoding: .utf8) ?? "").utf8)
    }

    package static func appendDiffChunk(
        _ output: Data,
        to combined: inout Data,
        legacyTextOutput: Bool
    ) {
        let chunk = legacyTextOutput ? diffTextChunkBytes(output) : output
        guard !chunk.isEmpty else { return }
        combined.append(chunk)
        if legacyTextOutput, combined.last != 10 { combined.append(10) }
    }

    package static func parseMergeTreeConflictFiles(_ stdout: String) -> [String] {
        stdout.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isHexObjectID($0) }
            .sorted()
    }

    package static func isHexObjectID(_ text: String) -> Bool {
        guard text.count >= 40 else { return false }
        return text.allSatisfy { character in
            character.isNumber || ("a" ... "f").contains(character.lowercased())
        }
    }
}
