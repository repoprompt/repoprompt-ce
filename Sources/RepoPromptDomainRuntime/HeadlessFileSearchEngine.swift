import Darwin
import Foundation
import MCP

/// Searches the standalone workspace in discovery order. Batches share host admission
/// and reuse one bounded read buffer each. Only the requested prefix of matches is kept.
enum HeadlessFileSearchEngine {
    private static let maxSearchFileBytes = MCPDomainHeadlessFileReader.maximumBytes
    private static let binaryProbeBytes = 8_192
    private static let batchSize = 16

    struct CandidateFile: Sendable {
        let path: String
        let relativePath: String
        let fileSize: Int?
    }

    struct SearchMatchEntry: Sendable {
        let relativePath: String
        let line: Int?
        let text: String?

        var mcpValue: Value {
            if let line, let text {
                return .object([
                    "path": .string(relativePath),
                    "line": .int(line),
                    "text": .string(text)
                ])
            }
            return .object(["path": .string(relativePath)])
        }
    }

    struct Matches: Sendable {
        // file_search promises an approximately 50k response. Keep counting after
        // the output prefix fills up, without retaining large lines in each worker.
        private(set) var entries: [SearchMatchEntry] = []
        private(set) var count = 0
        private var bytesLeft: Int

        init(countOnly: Bool) {
            bytesLeft = countOnly ? 0 : 50_000
        }

        mutating func record(_ entry: SearchMatchEntry) {
            count += 1
            guard bytesLeft > 0 else { return }
            let size = entry.relativePath.utf8.count + (entry.text?.utf8.count ?? 0) + 48
            guard size <= bytesLeft else {
                bytesLeft = 0
                return
            }
            bytesLeft -= size
            entries.append(entry)
        }

        mutating func append(_ other: Self, upTo limit: Int) {
            let accepted = min(limit - count, other.count)
            for entry in other.entries.prefix(accepted) {
                record(entry)
            }
            let omitted = accepted - min(accepted, other.entries.count)
            if omitted > 0 {
                count += omitted
                bytesLeft = 0
            }
        }
    }

    enum Matcher: Sendable {
        case literal(String, lowerASCII: [UInt8]?)
        case regex(NSRegularExpression, requiredPrefix: [UInt8]?)
        case glob(String)

        func matches(_ value: String) -> Bool {
            switch self {
            case let .regex(expression, _):
                expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
            case let .glob(pattern):
                MCPDomainCanonicalWorkspaceService.globMatches(pattern, value)
            case let .literal(pattern, _):
                value.localizedCaseInsensitiveContains(pattern)
            }
        }
    }

    private struct BatchResult: Sendable {
        let batchIndex: Int
        let matches: Matches
    }

    /// Reusable raw POSIX read buffer that avoids zero-filling or Swift `Array` element-by-element
    /// initialization before `Darwin.read`.
    private final class RawScratchBuffer {
        var pointer: UnsafeMutablePointer<UInt8>?
        var capacity: Int = 0
        var count: Int = 0

        func ensureCapacity(_ required: Int) throws {
            guard required > capacity else { return }
            let newCapacity = min(max(required, capacity * 2, 65_536), maxSearchFileBytes)
            guard let allocation = Darwin.realloc(pointer, newCapacity) else {
                throw POSIXError(.ENOMEM)
            }
            pointer = allocation.assumingMemoryBound(to: UInt8.self)
            capacity = newCapacity
        }

        deinit {
            if let pointer {
                Darwin.free(pointer)
            }
        }
    }

    static func compileMatcher(pattern: String, regexEnabled: Bool, wholeWord: Bool) throws -> Matcher {
        if regexEnabled {
            let expression = try NSRegularExpression(pattern: wholeWord ? "\\b(?:\(pattern))\\b" : pattern)
            return .regex(expression, requiredPrefix: requiredLiteralPrefix(pattern))
        }
        if pattern.contains("*") || pattern.contains("?") || pattern.contains("[") {
            return .glob(pattern)
        }
        if wholeWord {
            // ICU handles word boundaries beside non-ASCII letters and punctuation.
            let expression = try NSRegularExpression(
                pattern: "\\b\(NSRegularExpression.escapedPattern(for: pattern))\\b",
                options: .caseInsensitive
            )
            return .regex(expression, requiredPrefix: nil)
        }
        let fast = (1 ... 256).contains(pattern.utf8.count) && pattern.utf8.allSatisfy { $0 < 128 }
            && pattern.rangeOfCharacter(from: .newlines) == nil
        return .literal(pattern, lowerASCII: fast ? pattern.utf8.map(asciiLowercase) : nil)
    }

    /// Only infer a leading plain literal. Never parse nested ICU classes or escapes,
    /// and do not assume any particular branch or inline case mode.
    private static func requiredLiteralPrefix(_ pattern: String) -> [UInt8]? {
        guard !pattern.contains("|"), !pattern.contains("(?") else { return nil }
        var bytes = pattern.utf8[...]
        if bytes.first == UInt8(ascii: "^") { bytes = bytes.dropFirst() }
        var prefix: [UInt8] = []
        for byte in bytes {
            switch byte {
            case 48 ... 57, 65 ... 90, 97 ... 122, 95, 32:
                prefix.append(byte)
                continue
            case UInt8(ascii: "?"), UInt8(ascii: "*"), UInt8(ascii: "{"):
                _ = prefix.popLast()
            default:
                break
            }
            break
        }
        return prefix.count >= 2 ? prefix : nil
    }

    static func withIO<T: Sendable>(
        _ body: @escaping @Sendable (DomainBlockingCancellation) throws -> T
    ) async throws -> T {
        let lease = try await HostResourceBudget.shared.acquire(.io)
        defer { lease.release() }
        do {
            let value = try await DomainBlockingIO.run(body)
            try Task.checkCancellation()
            return value
        } catch DomainPersistenceError.cancelled {
            throw CancellationError()
        }
    }

    static func search(
        candidates: [CandidateFile], matcher: Matcher, searchesPaths: Bool,
        searchesContent: Bool, maxResults: Int, countOnly: Bool
    ) async throws -> Matches {
        var results = Matches(countOnly: countOnly)
        let workers = searchesContent ? min(8, ContentReadConcurrencyCapacity.maximumConcurrentReads) : 1
        let batch = searchesContent ? batchSize : max(1, candidates.count)
        let totalBatches = (candidates.count + batch - 1) / batch
        for start in stride(from: 0, to: totalBatches, by: workers) {
            try Task.checkCancellation()
            let remaining = maxResults - results.count
            let wave = try await withThrowingTaskGroup(of: BatchResult.self) { group in
                for index in start ..< min(totalBatches, start + workers) {
                    let first = index * batch
                    let slice = candidates[first ..< min(first + batch, candidates.count)]
                    group.addTask(priority: .utility) {
                        let reservation = searchesContent ? try await HostResourceBudget.shared.reserveContent() : nil
                        defer { reservation?.release() }
                        let matches = try await withIO { cancellation in
                            try scanSlice(
                                slice, matcher: matcher, searchesPaths: searchesPaths,
                                searchesContent: searchesContent, maxResults: remaining,
                                countOnly: countOnly, cancellation: cancellation
                            )
                        }
                        return BatchResult(batchIndex: index, matches: matches)
                    }
                }
                var collected: [BatchResult] = []
                for try await result in group { collected.append(result) }
                return collected.sorted { $0.batchIndex < $1.batchIndex }
            }
            for batch in wave {
                results.append(batch.matches, upTo: maxResults)
                if results.count >= maxResults { return results }
            }
        }
        return results
    }

    private static func scanSlice(
        _ candidates: ArraySlice<CandidateFile>, matcher: Matcher, searchesPaths: Bool,
        searchesContent: Bool, maxResults: Int, countOnly: Bool, cancellation: DomainBlockingCancellation
    ) throws -> Matches {
        var results = Matches(countOnly: countOnly)
        let scratchBuffer = RawScratchBuffer()
        for candidate in candidates {
            try cancellation.check()
            if results.count >= maxResults { break }
            if searchesPaths, matcher.matches(candidate.relativePath) {
                results.record(SearchMatchEntry(relativePath: candidate.relativePath, line: nil, text: nil))
                if results.count >= maxResults { break }
            }
            guard searchesContent else { continue }
            if let size = candidate.fileSize, size == 0 || size > maxSearchFileBytes { continue }
            guard try readTextCandidate(atPath: candidate.path, into: scratchBuffer, cancellation: cancellation),
                  let base = scratchBuffer.pointer
            else { continue }
            let remaining = maxResults - results.count
            try autoreleasepool {
                try scanFileBuffer(
                    UnsafeBufferPointer(start: base, count: scratchBuffer.count),
                    relativePath: candidate.relativePath, matcher: matcher,
                    maxMatches: remaining, results: &results, cancellation: cancellation
                )
            }
        }
        return results
    }

    /// Reads a non-empty, non-binary file (<= `maxSearchFileBytes`) into `buffer` using POSIX I/O,
    /// sniffing the first 8 KiB for `NUL` bytes before reading the rest of the file.
    private static func readTextCandidate(
        atPath path: String, into buffer: RawScratchBuffer, cancellation: DomainBlockingCancellation
    ) throws -> Bool {
        // Unreadable and vanished files are not matches. A replaced path must never
        // redirect a read outside the admitted root or block on a pipe.
        guard let fd = try? MCPDomainHeadlessFileReader.openWithoutSymlinks(path) else { return false }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= maxSearchFileBytes
        else { return false }

        let size = Int(info.st_size)
        let probe = min(size, binaryProbeBytes)
        try buffer.ensureCapacity(size)
        guard let base = buffer.pointer else { return false }
        var offset = 0
        while offset < size {
            try cancellation.check()
            let target = offset < probe ? probe : min(size, offset + 65_536)
            let n = Darwin.read(fd, base.advanced(by: offset), target - offset)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return false }
            offset += n
            if offset == probe, Darwin.memchr(base, 0, probe) != nil { return false }
        }
        buffer.count = size
        return true
    }

    private static func scanFileBuffer(
        _ buffer: UnsafeBufferPointer<UInt8>,
        relativePath: String,
        matcher: Matcher,
        maxMatches: Int,
        results: inout Matches,
        cancellation: DomainBlockingCancellation
    ) throws {
        guard let base = buffer.baseAddress, !buffer.isEmpty, maxMatches > 0 else { return }
        if case let .regex(_, prefix?) = matcher, !containsExactBytes(buffer, needle: prefix) { return }
        // Reject invalid UTF-8 as a unit, not just the malformed lines. A BOM is
        // stripped only at file start. ASCII-only LF files take the byte fast path.
        let start = buffer.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        guard let text = String(bytes: UnsafeBufferPointer(rebasing: buffer[start...]), encoding: .utf8) else { return }
        let ascii = text.utf16.count == buffer.count - start
        let simpleLines = Darwin.memchr(base, 13, buffer.count) == nil
            && Darwin.memchr(base, 11, buffer.count) == nil
            && Darwin.memchr(base, 12, buffer.count) == nil
            && (ascii || (!containsExactBytes(buffer, needle: [0xC2, 0x85])
                && !containsExactBytes(buffer, needle: [0xE2, 0x80, 0xA8])
                && !containsExactBytes(buffer, needle: [0xE2, 0x80, 0xA9])))
        if simpleLines, ascii, case let .literal(_, lower?) = matcher {
            let first = lower[0]
            try scanASCIILiteral(
                buffer: UnsafeBufferPointer(rebasing: buffer[start...]), lowerNeedle: lower,
                firstLower: first, firstUpper: (97 ... 122).contains(first) ? first - 32 : first,
                relativePath: relativePath, maxMatches: maxMatches, results: &results, cancellation: cancellation
            )
            return
        }

        // Evaluate expressions independently on each line. Whole-file matching is
        // not a valid gate for line-local anchors, lookarounds or word boundaries.
        var lineStart = start
        var number = 1
        let limit = results.count + maxMatches
        while lineStart <= buffer.count, results.count < limit {
            if number % 64 == 1 { try cancellation.check() }
            let (end, width) = simpleLines
                ? (findLineEnd(base: base, from: lineStart, count: buffer.count), 1)
                : try nextDelimiter(buffer, from: lineStart, cancellation: cancellation)
            let line = String(decoding: buffer[lineStart ..< end], as: UTF8.self)
            if matcher.matches(line) {
                results.record(SearchMatchEntry(relativePath: relativePath, line: number, text: line))
            }
            lineStart = end + width
            number += 1
        }
    }

    private static func nextDelimiter(
        _ bytes: UnsafeBufferPointer<UInt8>, from start: Int, cancellation: DomainBlockingCancellation
    ) throws -> (Int, Int) {
        for i in start ..< bytes.count {
            if i % 65_536 == 0 { try cancellation.check() }
            switch bytes[i] {
            case 13:
                return (i, i + 1 < bytes.count && bytes[i + 1] == 10 ? 2 : 1)
            case 10 ... 12:
                return (i, 1)
            case 0xC2 where i + 1 < bytes.count && bytes[i + 1] == 0x85:
                return (i, 2)
            case 0xE2 where i + 2 < bytes.count && bytes[i + 1] == 0x80
                && (bytes[i + 2] == 0xA8 || bytes[i + 2] == 0xA9):
                return (i, 3)
            default:
                continue
            }
        }
        return (bytes.count, 1)
    }

    private static func scanASCIILiteral(
        buffer: UnsafeBufferPointer<UInt8>,
        lowerNeedle: [UInt8],
        firstLower: UInt8,
        firstUpper: UInt8,
        relativePath: String,
        maxMatches: Int,
        results: inout Matches,
        cancellation: DomainBlockingCancellation
    ) throws {
        let needleCount = lowerNeedle.count
        let bufferCount = buffer.count
        guard needleCount > 0, bufferCount >= needleCount, let base = buffer.baseAddress else { return }

        try lowerNeedle.withUnsafeBufferPointer { needle in
            guard let needleBase = needle.baseAddress else { return }

            let lastPossibleStart = bufferCount - needleCount
            let firstLowerInt = Int32(firstLower)
            let firstUpperInt = Int32(firstUpper)
            let isCaseVariant = firstLower != firstUpper

            var searchPos = 0
            var nextLowerPos = -1
            var nextUpperPos = -1
            var lineCountCursor = 0
            var currentLineNumber = 1
            var matchesAdded = 0

            var nextCancellationCheck = 0
            while searchPos <= lastPossibleStart, matchesAdded < maxMatches {
                if searchPos >= nextCancellationCheck {
                    try cancellation.check()
                    nextCancellationCheck = searchPos + 65_536
                }
                // Jump to the next occurrence of firstLower or firstUpper using SIMD memchr.
                let scanLen = lastPossibleStart - searchPos + 1
                if nextLowerPos < searchPos {
                    if let ptr = Darwin.memchr(base.advanced(by: searchPos), firstLowerInt, scanLen) {
                        nextLowerPos = base.distance(to: ptr.assumingMemoryBound(to: UInt8.self))
                    } else {
                        nextLowerPos = Int.max
                    }
                }
                if isCaseVariant {
                    if nextUpperPos < searchPos {
                        if let ptr = Darwin.memchr(base.advanced(by: searchPos), firstUpperInt, scanLen) {
                            nextUpperPos = base.distance(to: ptr.assumingMemoryBound(to: UInt8.self))
                        } else {
                            nextUpperPos = Int.max
                        }
                    }
                    let candidatePos = min(nextLowerPos, nextUpperPos)
                    if candidatePos == Int.max { break }
                    searchPos = candidatePos
                } else {
                    if nextLowerPos == Int.max { break }
                    searchPos = nextLowerPos
                }

                var matched = true
                if needleCount > 1 {
                    var j = 1
                    while j < needleCount {
                        if asciiLowercase(base[searchPos + j]) != needleBase[j] {
                            matched = false
                            break
                        }
                        j += 1
                    }
                }

                if !matched {
                    searchPos += 1
                    continue
                }

                // Advance incremental line counter to this match.
                currentLineNumber += countNewlines(base: base, from: lineCountCursor, to: searchPos)
                lineCountCursor = searchPos

                // Locate enclosing line boundaries.
                let lineStart = findLineStart(base: base, before: searchPos)
                let lineEnd = findLineEnd(base: base, from: searchPos + needleCount, count: bufferCount)
                let trimmedEnd = (lineEnd > lineStart && base[lineEnd - 1] == 0x0D) ? lineEnd - 1 : lineEnd

                if let lineText = String(bytes: buffer[lineStart ..< trimmedEnd], encoding: .utf8) {
                    results.record(SearchMatchEntry(
                        relativePath: relativePath,
                        line: currentLineNumber,
                        text: lineText
                    ))
                    matchesAdded += 1
                }

                // Move past this line so each matching line is reported at most once.
                if lineEnd < bufferCount {
                    currentLineNumber += 1
                    lineCountCursor = lineEnd + 1
                    searchPos = lineEnd + 1
                } else {
                    break
                }
            }
        }
    }

    @inline(__always)
    private static func containsExactBytes(_ haystack: UnsafeBufferPointer<UInt8>, needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count, let hPtr = haystack.baseAddress else { return false }
        return needle.withUnsafeBytes { nBuf in
            guard let nPtr = nBuf.baseAddress else { return false }
            return Darwin.memmem(hPtr, haystack.count, nPtr, nBuf.count) != nil
        }
    }

    @inline(__always)
    private static func countNewlines(base: UnsafePointer<UInt8>, from start: Int, to end: Int) -> Int {
        guard end > start else { return 0 }
        var count = 0
        var pos = start
        while pos < end {
            guard let found = Darwin.memchr(base.advanced(by: pos), 0x0A, end - pos) else {
                break
            }
            count += 1
            pos = base.distance(to: found.assumingMemoryBound(to: UInt8.self)) + 1
        }
        return count
    }

    @inline(__always)
    private static func findLineStart(base: UnsafePointer<UInt8>, before pos: Int) -> Int {
        var idx = pos
        while idx > 0 {
            idx -= 1
            if base[idx] == 0x0A {
                return idx + 1
            }
        }
        return 0
    }

    @inline(__always)
    private static func findLineEnd(base: UnsafePointer<UInt8>, from pos: Int, count: Int) -> Int {
        guard pos < count else { return count }
        guard let found = Darwin.memchr(base.advanced(by: pos), 0x0A, count - pos) else {
            return count
        }
        return base.distance(to: found.assumingMemoryBound(to: UInt8.self))
    }

    @inline(__always)
    private static func asciiLowercase(_ byte: UInt8) -> UInt8 {
        (byte >= 65 && byte <= 90) ? byte &+ 32 : byte
    }
}
