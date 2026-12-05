import Foundation
import RepoPromptFileSystem

/// Utilities for parsing unified diff patches and managing truncation.
package enum GitDiffPatchParsing {
    // MARK: - Types

    /// A parsed hunk from a unified diff.
    package struct ParsedHunk: Equatable {
        package let header: String
        package let oldStart: Int
        package let oldLines: Int
        package let newStart: Int
        package let newLines: Int
        package let content: String

        package init(
            header: String,
            oldStart: Int,
            oldLines: Int,
            newStart: Int,
            newLines: Int,
            content: String
        ) {
            self.header = header
            self.oldStart = oldStart
            self.oldLines = oldLines
            self.newStart = newStart
            self.newLines = newLines
            self.content = content
        }
    }

    /// A file with its parsed hunks for inline diff responses.
    package struct ParsedFileHunks {
        package let path: String
        package let status: String
        package let insertions: Int
        package let deletions: Int
        package let hunks: [ParsedHunk]

        /// Total line count (header + content lines per hunk)
        package var lineCount: Int {
            hunks.reduce(0) { $0 + 1 + $1.content.components(separatedBy: "\n").count }
        }

        package init(
            path: String,
            status: String,
            insertions: Int,
            deletions: Int,
            hunks: [ParsedHunk]
        ) {
            self.path = path
            self.status = status
            self.insertions = insertions
            self.deletions = deletions
            self.hunks = hunks
        }
    }

    /// Result of truncation operation.
    package struct TruncationResult {
        package let files: [ParsedFileHunks]
        package let truncated: Bool
        package let note: String?

        package init(
            files: [ParsedFileHunks],
            truncated: Bool,
            note: String? = nil
        ) {
            self.files = files
            self.truncated = truncated
            self.note = note
        }
    }

    // MARK: - Hunk Parsing

    /// Regular expression for hunk headers: @@ -start,count +start,count @@
    private static let hunkHeaderRegex = try! NSRegularExpression(
        pattern: #"^@@\s*-(\d+)(?:,(\d+))?\s*\+(\d+)(?:,(\d+))?\s*@@"#,
        options: []
    )

    /// Parses hunks from a patch text (single file diff).
    package static func parseHunks(from patchText: String) -> [ParsedHunk] {
        let lines = patchText.components(separatedBy: "\n")
        var hunks: [ParsedHunk] = []
        var currentHunkHeader: String?
        var currentHunkContent: [String] = []
        var currentHunkMeta: (oldStart: Int, oldLines: Int, newStart: Int, newLines: Int)?

        for line in lines {
            if line.hasPrefix("@@") {
                // Finalize previous hunk if any
                if let header = currentHunkHeader, let meta = currentHunkMeta {
                    hunks.append(ParsedHunk(
                        header: header,
                        oldStart: meta.oldStart,
                        oldLines: meta.oldLines,
                        newStart: meta.newStart,
                        newLines: meta.newLines,
                        content: currentHunkContent.joined(separator: "\n")
                    ))
                }

                // Parse new hunk header
                currentHunkHeader = line
                currentHunkContent = []
                currentHunkMeta = parseHunkHeader(line)
            } else if currentHunkHeader != nil {
                // Inside a hunk, collect content lines
                currentHunkContent.append(line)
            }
            // Lines before first hunk (diff headers) are ignored
        }

        // Finalize last hunk
        if let header = currentHunkHeader, let meta = currentHunkMeta {
            hunks.append(ParsedHunk(
                header: header,
                oldStart: meta.oldStart,
                oldLines: meta.oldLines,
                newStart: meta.newStart,
                newLines: meta.newLines,
                content: currentHunkContent.joined(separator: "\n")
            ))
        }

        return hunks
    }

    /// Parses the numeric values from a hunk header line.
    package static func parseHunkHeader(_ line: String) -> (oldStart: Int, oldLines: Int, newStart: Int, newLines: Int)? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = hunkHeaderRegex.firstMatch(in: line, options: [], range: range) else {
            return nil
        }

        func intAt(_ index: Int) -> Int {
            guard let swiftRange = Range(match.range(at: index), in: line) else {
                return index == 2 || index == 4 ? 1 : 0 // Default count is 1 if not specified
            }
            return Int(line[swiftRange]) ?? (index == 2 || index == 4 ? 1 : 0)
        }

        let oldStart = intAt(1)
        let oldLines = match.range(at: 2).location != NSNotFound ? intAt(2) : 1
        let newStart = intAt(3)
        let newLines = match.range(at: 4).location != NSNotFound ? intAt(4) : 1

        return (oldStart, oldLines, newStart, newLines)
    }

    // MARK: - Truncation

    /// Truncates patches to fit within a line budget.
    ///
    /// Strategy:
    /// 1. Sort files by churn (insertions + deletions) descending
    /// 2. Include full patches until budget is exhausted
    /// 3. For remaining files, include only headers with truncation markers
    ///
    /// - Parameters:
    ///   - files: Files with their parsed hunks
    ///   - maxLines: Maximum total lines to include
    /// - Returns: Truncated files, whether truncation occurred, and a note about omitted content
    package static func truncatePatches(
        files: [ParsedFileHunks],
        maxLines: Int
    ) -> TruncationResult {
        guard maxLines > 0 else {
            return TruncationResult(files: [], truncated: true, note: "No lines available")
        }

        // Sort by churn (highest first) to prioritize important changes
        let sorted = files.sorted { ($0.insertions + $0.deletions) > ($1.insertions + $1.deletions) }

        var result: [ParsedFileHunks] = []
        var usedLines = 0
        var omittedFiles: [(path: String, lines: Int)] = []

        for file in sorted {
            let fileLines = file.lineCount
            if usedLines + fileLines <= maxLines {
                // Include full file
                result.append(file)
                usedLines += fileLines
            } else {
                // File doesn't fit, try to include truncated version
                let remainingBudget = maxLines - usedLines
                if remainingBudget > 0 {
                    // Try to include some hunks
                    let truncated = truncateFileHunks(file, maxLines: remainingBudget)
                    if truncated.lineCount > 0 {
                        result.append(truncated)
                        usedLines += truncated.lineCount
                    }
                }
                omittedFiles.append((file.path, fileLines))
            }
        }

        let truncated = !omittedFiles.isEmpty
        var note: String?
        if truncated {
            let omittedList = omittedFiles
                .prefix(5)
                .map { "\($0.path) (\($0.lines) lines)" }
                .joined(separator: ", ")
            let moreCount = max(0, omittedFiles.count - 5)
            let moreText = moreCount > 0 ? " and \(moreCount) more" : ""
            note = "Showing \(usedLines) of \(files.reduce(0) { $0 + $1.lineCount }) lines. Omitted: \(omittedList)\(moreText)"
        }

        return TruncationResult(files: result, truncated: truncated, note: note)
    }

    /// Truncates a single file's hunks to fit within a line budget.
    private static func truncateFileHunks(_ file: ParsedFileHunks, maxLines: Int) -> ParsedFileHunks {
        var truncatedHunks: [ParsedHunk] = []
        var usedLines = 0

        for hunk in file.hunks {
            let hunkLines = 1 + hunk.content.components(separatedBy: "\n").count
            if usedLines + hunkLines <= maxLines {
                truncatedHunks.append(hunk)
                usedLines += hunkLines
            } else {
                // Partial hunk inclusion
                let remainingBudget = maxLines - usedLines - 1 // -1 for header
                if remainingBudget > 0 {
                    let contentLines = hunk.content.components(separatedBy: "\n")
                    let includedContent = contentLines.prefix(remainingBudget).joined(separator: "\n")
                    let omittedCount = contentLines.count - remainingBudget
                    let truncatedContent = includedContent + "\n[+\(omittedCount) more lines]"
                    truncatedHunks.append(ParsedHunk(
                        header: hunk.header,
                        oldStart: hunk.oldStart,
                        oldLines: hunk.oldLines,
                        newStart: hunk.newStart,
                        newLines: hunk.newLines,
                        content: truncatedContent
                    ))
                }
                break
            }
        }

        return ParsedFileHunks(
            path: file.path,
            status: file.status,
            insertions: file.insertions,
            deletions: file.deletions,
            hunks: truncatedHunks
        )
    }

    // MARK: - Statistics

    /// Counts insertions and deletions from a patch text.
    package static func countChanges(in patchText: String) -> (insertions: Int, deletions: Int) {
        var insertions = 0
        var deletions = 0

        for line in patchText.components(separatedBy: "\n") {
            if line.hasPrefix("+"), !line.hasPrefix("+++") {
                insertions += 1
            } else if line.hasPrefix("-"), !line.hasPrefix("---") {
                deletions += 1
            }
        }

        return (insertions, deletions)
    }

    // MARK: - Changed Lines Extraction

    /// A single changed line from a diff.
    package struct ChangedLine: Equatable {
        package let path: String
        package let lineNumber: Int
        package let changeType: Character // "+" or "-"
        package let content: String

        package init(
            path: String,
            lineNumber: Int,
            changeType: Character,
            content: String
        ) {
            self.path = path
            self.lineNumber = lineNumber
            self.changeType = changeType
            self.content = content
        }
    }

    /// Extracts all changed lines from a per-file patch dictionary.
    /// - Parameter perFilePatches: Dictionary mapping git paths to their patch text
    /// - Returns: Array of changed lines with path, line number, change type, and content
    package static func extractChangedLines(from perFilePatches: [String: String]) -> [ChangedLine] {
        var result: [ChangedLine] = []

        for (gitPath, patchText) in perFilePatches.sorted(by: { $0.key < $1.key }) {
            result.append(contentsOf: extractChangedLines(from: patchText, path: gitPath))
        }

        return result
    }

    /// Extracts changed lines from a single file's patch text.
    private static func extractChangedLines(from patchText: String, path: String) -> [ChangedLine] {
        var result: [ChangedLine] = []
        var oldLine = 0
        var newLine = 0

        for line in patchText.components(separatedBy: "\n") {
            // Parse hunk header to reset line counters
            if line.hasPrefix("@@") {
                if let meta = parseHunkHeader(line) {
                    oldLine = meta.oldStart
                    newLine = meta.newStart
                }
                continue
            }

            // Skip diff headers
            if line.hasPrefix("+++") || line.hasPrefix("---") ||
                line.hasPrefix("diff --git") || line.hasPrefix("index ")
            {
                continue
            }

            // Addition: use new line number
            if line.hasPrefix("+") {
                let content = String(line.dropFirst())
                result.append(ChangedLine(path: path, lineNumber: newLine, changeType: "+", content: content))
                newLine += 1
                continue
            }

            // Deletion: use old line number
            if line.hasPrefix("-") {
                let content = String(line.dropFirst())
                result.append(ChangedLine(path: path, lineNumber: oldLine, changeType: "-", content: content))
                oldLine += 1
                continue
            }

            // Context line: advance both counters
            if line.hasPrefix(" ") {
                oldLine += 1
                newLine += 1
                continue
            }

            // "\ No newline at end of file" marker - skip
            if line.hasPrefix("\\") {
                continue
            }
        }

        return result
    }

    /// Builds a TSV string for changed lines.
    /// Format: path\tline_number\tchange_type\tcontent
    package static func buildChangedLinesTsv(from perFilePatches: [String: String]) -> String {
        let changedLines = extractChangedLines(from: perFilePatches)

        var lines: [String] = []
        lines.append("path\tline_number\tchange_type\tcontent")

        for cl in changedLines {
            let row = [cl.path, String(cl.lineNumber), String(cl.changeType), cl.content].joined(separator: "\t")
            lines.append(row)
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Unified Diff Splitting

    /// Split a unified diff output into per-file diff strings.
    package static func splitUnifiedDiffByFile(_ diff: String) -> [String: String] {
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

    package static func normalizeBatchedUntrackedDiffPaths(_ output: String) -> String {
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

    private struct PatchHeaderPaths {
        let oldPath: String
        let newPath: String
        let prefixes: Set<String>
    }

    private static let defaultPatchHeaderPrefixes: Set<String> = ["a/", "b/"]

    private static let knownPatchHeaderPrefixPairs: [(old: String, new: String)] = [
        ("a/", "b/"),
        ("c/", "w/"),
        ("i/", "w/"),
        ("o/", "w/"),
        ("1/", "2/")
    ]

    private static func finalizeUnifiedDiffBlock(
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

    private static func canonicalPath(forUnifiedDiffBlock block: [String]) -> String? {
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

    private static func parseDiffGitHeaderPaths(_ line: String) -> PatchHeaderPaths? {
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

    private static func parseGitPathRemainder(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.first == "\"" {
            return parseDiffGitTokens(trimmed).first
        }
        return trimmed
    }

    private static func normalizePatchHeaderPath(_ rawPath: String, stripping prefixes: Set<String>? = nil) -> String? {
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

    private static func patchHeaderPrefixes(oldRawPath: String?, newRawPath: String?) -> Set<String> {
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

    private static func patchHeaderPrefix(in rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }
        let prefix = String(trimmed.prefix(2))
        guard knownPatchHeaderPrefixPairs.contains(where: { $0.old == prefix || $0.new == prefix }) else {
            return nil
        }
        return prefix
    }

    private static func parseDiffGitTokens(_ input: String) -> [String] {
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

    private static func unescapeGitDiffCharacter(_ ch: Character) -> Character {
        switch ch {
        case "n": "\n"
        case "t": "\t"
        case "r": "\r"
        case "\"": "\""
        case "\\": "\\"
        default: ch
        }
    }

    private static func parseOctalEscape(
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
}
