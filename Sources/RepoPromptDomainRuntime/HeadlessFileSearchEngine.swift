import Darwin
import Foundation
import MCP
import RepoPromptC

/// High-throughput, zero-`NSString`-bridging file search engine for headless
/// `MCPDomainCanonicalWorkspaceService.searchFiles`.
///
/// Key properties:
/// - Skips binary files via an 8 KiB `NUL`-byte header probe and caps scanned files at 10 MiB.
/// - Compiles matchers (including whole-word and regex) exactly once per search call.
/// - Pre-filters raw UTF-8 bytes directly (SIMD `memmem` for regex literal hints, tight ASCII
///   byte scan for literal queries) before ever splitting lines or decoding `String`.
/// - Scans candidate files in bounded parallel batches with deterministic output ordering and
///   early stopping once `maxResults` is reached.
enum HeadlessFileSearchEngine {
    static let maxSearchFileBytes: Int64 = 10_000_000
    static let binaryProbeBytes = 8_192
    private static let batchSize = 16

    struct CandidateFile: Sendable {
        let index: Int
        let url: URL
        let relativePath: String
        let fileSize: Int64?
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

    enum ContentMatcher: Sendable {
        case asciiLiteral(lowerNeedle: [UInt8], firstLower: UInt8, firstUpper: UInt8, wholeWord: Bool)
        case regex(wholeFile: NSRegularExpression, perLine: NSRegularExpression, asciiHint: [UInt8]?)
        case glob(pattern: String)
        case unicodeLiteral(pattern: String, wholeWordRegex: NSRegularExpression?)
    }

    private struct BatchResult: Sendable {
        let batchIndex: Int
        let entries: [SearchMatchEntry]
    }

    /// Reusable raw POSIX read buffer that avoids zero-filling or Swift `Array` element-by-element
    /// initialization before `Darwin.read`.
    private final class RawScratchBuffer {
        var pointer: UnsafeMutablePointer<UInt8>?
        var capacity: Int = 0
        var count: Int = 0

        init(initialCapacity: Int = 65_536) {
            ensureCapacity(initialCapacity)
        }

        func ensureCapacity(_ required: Int) {
            guard required > capacity else { return }
            let newCapacity = max(required, capacity * 2, 65_536)
            if let existing = pointer {
                guard let grown = Darwin.realloc(existing, newCapacity) else {
                    fatalError("Failed to grow HeadlessFileSearchEngine scratch buffer to \(newCapacity) bytes")
                }
                pointer = grown.assumingMemoryBound(to: UInt8.self)
            } else {
                guard let allocated = Darwin.malloc(newCapacity) else {
                    fatalError("Failed to allocate HeadlessFileSearchEngine scratch buffer of \(newCapacity) bytes")
                }
                pointer = allocated.assumingMemoryBound(to: UInt8.self)
            }
            capacity = newCapacity
        }

        deinit {
            if let pointer {
                Darwin.free(pointer)
            }
        }
    }

    static func compileContentMatcher(
        pattern: String,
        regexEnabled: Bool,
        wholeWord: Bool
    ) throws -> ContentMatcher {
        if regexEnabled {
            let regexPattern = wholeWord ? "\\b(?:\(pattern))\\b" : pattern
            let perLine = try NSRegularExpression(pattern: regexPattern)
            let wholeFile = try NSRegularExpression(pattern: regexPattern, options: [.anchorsMatchLines])
            let hint = extractRequiredASCIILiteral(from: pattern)
            return .regex(wholeFile: wholeFile, perLine: perLine, asciiHint: hint)
        }
        if containsWildcard(pattern) {
            return .glob(pattern: pattern)
        }
        let utf8Bytes = Array(pattern.utf8)
        if !utf8Bytes.isEmpty, utf8Bytes.allSatisfy({ $0 < 0x80 }) {
            let lower = utf8Bytes.map(asciiLowercase)
            let firstLower = lower[0]
            let firstUpper = (firstLower >= 97 && firstLower <= 122) ? firstLower - 32 : firstLower
            return .asciiLiteral(
                lowerNeedle: lower,
                firstLower: firstLower,
                firstUpper: firstUpper,
                wholeWord: wholeWord
            )
        }
        let wholeWordRegex: NSRegularExpression? = if wholeWord {
            try NSRegularExpression(
                pattern: "\\b\(NSRegularExpression.escapedPattern(for: pattern))\\b",
                options: .caseInsensitive
            )
        } else {
            nil
        }
        return .unicodeLiteral(pattern: pattern, wholeWordRegex: wholeWordRegex)
    }

    /// Conservatively extracts a required contiguous case-sensitive ASCII literal run from a regex
    /// pattern to pre-filter files with `memmem` before invoking `NSRegularExpression`.
    ///
    /// Returns `nil` whenever the pattern contains top-level alternation (`|`) or cannot be proven
    /// to require a literal of at least 2 ASCII bytes, ensuring zero false negatives.
    static func extractRequiredASCIILiteral(from pattern: String) -> [UInt8]? {
        let bytes = Array(pattern.utf8)
        guard !bytes.isEmpty else { return nil }

        var groupDepth = 0
        var inCharClass = false
        var bestRun: [UInt8] = []
        var currentRun: [UInt8] = []
        var i = 0

        func flushCurrent() {
            if currentRun.count > bestRun.count {
                bestRun = currentRun
            }
            currentRun.removeAll(keepingCapacity: true)
        }

        func nextByteIsOptionalQuantifier(after index: Int) -> Bool {
            let next = index + 1
            guard next < bytes.count else { return false }
            let c = bytes[next]
            if c == UInt8(ascii: "*") || c == UInt8(ascii: "?") {
                return true
            }
            if c == UInt8(ascii: "{") {
                // `{0` or `{0,n}` makes the preceding token optional.
                return next + 1 < bytes.count && bytes[next + 1] == UInt8(ascii: "0")
            }
            return false
        }

        while i < bytes.count {
            let c = bytes[i]
            if inCharClass {
                if c == UInt8(ascii: "\\"), i + 1 < bytes.count {
                    i += 2
                    continue
                }
                if c == UInt8(ascii: "]") {
                    inCharClass = false
                }
                i += 1
                continue
            }

            if c == UInt8(ascii: "|") {
                // Top-level alternation means no single literal from one branch is guaranteed.
                if groupDepth == 0 { return nil }
                flushCurrent()
                i += 1
                continue
            }

            if c == UInt8(ascii: "(") {
                flushCurrent()
                // Inline flags like (?i) could enable case-insensitivity; bail out conservatively.
                if i + 1 < bytes.count, bytes[i + 1] == UInt8(ascii: "?") {
                    return nil
                }
                groupDepth += 1
                i += 1
                continue
            }
            if c == UInt8(ascii: ")") {
                flushCurrent()
                groupDepth = max(0, groupDepth - 1)
                i += 1
                continue
            }
            if c == UInt8(ascii: "[") {
                flushCurrent()
                inCharClass = true
                i += 1
                continue
            }

            if groupDepth > 0 {
                if c == UInt8(ascii: "\\"), i + 1 < bytes.count {
                    i += 2
                } else {
                    i += 1
                }
                continue
            }

            if c == UInt8(ascii: "\\") {
                guard i + 1 < bytes.count else {
                    flushCurrent()
                    break
                }
                let escaped = bytes[i + 1]
                // Bail out conservatively on multi-character escape sequences (\xHH, \uHHHH, \p{...}, \Q...\E, backrefs).
                if escaped == UInt8(ascii: "x") || escaped == UInt8(ascii: "u") || escaped == UInt8(ascii: "U")
                    || escaped == UInt8(ascii: "p") || escaped == UInt8(ascii: "P") || escaped == UInt8(ascii: "N")
                    || escaped == UInt8(ascii: "c") || escaped == UInt8(ascii: "Q")
                    || (escaped >= UInt8(ascii: "0") && escaped <= UInt8(ascii: "9"))
                {
                    return nil
                }
                // Escaped punctuation/metacharacters represent literal ASCII characters.
                if isEscapedLiteralPunctuation(escaped) {
                    if nextByteIsOptionalQuantifier(after: i + 1) {
                        flushCurrent()
                    } else {
                        currentRun.append(escaped)
                    }
                } else {
                    flushCurrent()
                }
                i += 2
                continue
            }

            if isRegexMetaByte(c) {
                flushCurrent()
                if c == UInt8(ascii: "{") {
                    // Skip quantifier body `{m,n}`.
                    while i < bytes.count, bytes[i] != UInt8(ascii: "}") {
                        i += 1
                    }
                }
                i += 1
                continue
            }

            if c < 0x80 {
                if nextByteIsOptionalQuantifier(after: i) {
                    flushCurrent()
                } else {
                    currentRun.append(c)
                }
            } else {
                flushCurrent()
            }
            i += 1
        }
        flushCurrent()
        return bestRun.count >= 2 ? bestRun : nil
    }

    static func search(
        candidates: [CandidateFile],
        pattern: String,
        searchesPaths: Bool,
        searchesContent: Bool,
        regexEnabled: Bool,
        wholeWord: Bool,
        maxResults: Int
    ) async throws -> [SearchMatchEntry] {
        guard !candidates.isEmpty, maxResults > 0 else { return [] }
        let contentMatcher: ContentMatcher? = searchesContent
            ? try compileContentMatcher(pattern: pattern, regexEnabled: regexEnabled, wholeWord: wholeWord)
            : nil
        let pathRegex: NSRegularExpression? = if searchesPaths, regexEnabled {
            try NSRegularExpression(pattern: wholeWord ? "\\b(?:\(pattern))\\b" : pattern)
        } else if searchesPaths, wholeWord, !containsWildcard(pattern) {
            try NSRegularExpression(
                pattern: "\\b\(NSRegularExpression.escapedPattern(for: pattern))\\b",
                options: .caseInsensitive
            )
        } else {
            nil
        }

        // Fast path: path-only or tiny candidate sets don't need TaskGroup overhead.
        if !searchesContent || candidates.count <= batchSize {
            return try scanSlice(
                candidates[...],
                pattern: pattern,
                searchesPaths: searchesPaths,
                pathRegex: pathRegex,
                contentMatcher: contentMatcher,
                maxResults: maxResults
            )
        }

        let workerLimit = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))
        let totalBatches = (candidates.count + batchSize - 1) / batchSize
        var results: [SearchMatchEntry] = []
        results.reserveCapacity(min(maxResults, 64))

        var waveStart = 0
        while waveStart < totalBatches, results.count < maxResults {
            try Task.checkCancellation()
            let waveEnd = min(totalBatches, waveStart + workerLimit)
            let remainingBudget = maxResults - results.count

            let waveResults = try await withThrowingTaskGroup(of: BatchResult.self, returning: [BatchResult].self) { group in
                for batchIndex in waveStart ..< waveEnd {
                    let start = batchIndex * batchSize
                    let end = min(candidates.count, start + batchSize)
                    let slice = Array(candidates[start ..< end])
                    group.addTask(priority: .utility) {
                        try Task.checkCancellation()
                        let entries = try scanSlice(
                            slice[...],
                            pattern: pattern,
                            searchesPaths: searchesPaths,
                            pathRegex: pathRegex,
                            contentMatcher: contentMatcher,
                            maxResults: remainingBudget
                        )
                        return BatchResult(batchIndex: batchIndex, entries: entries)
                    }
                }
                var collected: [BatchResult] = []
                collected.reserveCapacity(waveEnd - waveStart)
                for try await batch in group {
                    collected.append(batch)
                }
                return collected.sorted { $0.batchIndex < $1.batchIndex }
            }

            for batch in waveResults {
                for entry in batch.entries {
                    results.append(entry)
                    if results.count >= maxResults { break }
                }
                if results.count >= maxResults { break }
            }
            waveStart = waveEnd
        }

        return results
    }

    private static func scanSlice(
        _ candidates: ArraySlice<CandidateFile>,
        pattern: String,
        searchesPaths: Bool,
        pathRegex: NSRegularExpression?,
        contentMatcher: ContentMatcher?,
        maxResults: Int
    ) throws -> [SearchMatchEntry] {
        var results: [SearchMatchEntry] = []
        let scratchBuffer = RawScratchBuffer(initialCapacity: 65_536)

        for candidate in candidates {
            try Task.checkCancellation()
            if results.count >= maxResults { break }

            if searchesPaths, matchesPath(pattern, value: candidate.relativePath, regex: pathRegex) {
                results.append(SearchMatchEntry(relativePath: candidate.relativePath, line: nil, text: nil))
                if results.count >= maxResults { break }
            }

            guard let contentMatcher else { continue }
            if let fileSize = candidate.fileSize, fileSize == 0 || fileSize > maxSearchFileBytes {
                continue
            }

            let remaining = maxResults - results.count
            guard readTextCandidate(atPath: candidate.url.path, into: scratchBuffer),
                  let base = scratchBuffer.pointer
            else {
                continue
            }
            let buf = UnsafeBufferPointer(start: base, count: scratchBuffer.count)
            scanFileBuffer(
                buf,
                relativePath: candidate.relativePath,
                matcher: contentMatcher,
                maxMatches: remaining,
                results: &results
            )
        }
        return results
    }

    /// Reads a non-empty, non-binary file (<= `maxSearchFileBytes`) into `buffer` using POSIX I/O,
    /// sniffing the first 8 KiB for `NUL` bytes before reading the rest of the file.
    private static func readTextCandidate(atPath path: String, into buffer: RawScratchBuffer) -> Bool {
        let fd = path.withCString { Darwin.open($0, O_RDONLY | O_CLOEXEC) }
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else { return false }
        let fileSize = info.st_size
        guard fileSize > 0, fileSize <= maxSearchFileBytes else { return false }
        let totalSize = Int(fileSize)

        buffer.ensureCapacity(totalSize)
        guard let base = buffer.pointer else { return false }

        let probeTarget = min(totalSize, binaryProbeBytes)
        var totalRead = 0
        while totalRead < probeTarget {
            let n = Darwin.read(fd, base.advanced(by: totalRead), probeTarget - totalRead)
            if n > 0 {
                totalRead += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                buffer.count = 0
                return false
            }
        }
        if totalRead == 0 {
            buffer.count = 0
            return false
        }
        // Reject binary files immediately based on NUL byte in the 8 KiB header probe.
        if Darwin.memchr(base, 0, totalRead) != nil {
            buffer.count = 0
            return false
        }
        while totalRead < totalSize {
            let n = Darwin.read(fd, base.advanced(by: totalRead), totalSize - totalRead)
            if n > 0 {
                totalRead += n
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                buffer.count = 0
                return false
            }
        }
        guard totalRead == totalSize else {
            buffer.count = 0
            return false
        }
        buffer.count = totalSize
        return true
    }

    private static func scanFileBuffer(
        _ buffer: UnsafeBufferPointer<UInt8>,
        relativePath: String,
        matcher: ContentMatcher,
        maxMatches: Int,
        results: inout [SearchMatchEntry]
    ) {
        guard !buffer.isEmpty, maxMatches > 0 else { return }

        switch matcher {
        case let .asciiLiteral(lowerNeedle, firstLower, firstUpper, wholeWord):
            scanASCIILiteral(
                buffer: buffer,
                lowerNeedle: lowerNeedle,
                firstLower: firstLower,
                firstUpper: firstUpper,
                wholeWord: wholeWord,
                relativePath: relativePath,
                maxMatches: maxMatches,
                results: &results
            )

        case let .regex(wholeFile, perLine, asciiHint):
            if let asciiHint, !containsExactBytes(buffer, needle: asciiHint) {
                return
            }
            autoreleasepool {
                scanRegex(
                    buffer: buffer,
                    wholeFile: wholeFile,
                    perLine: perLine,
                    relativePath: relativePath,
                    maxMatches: maxMatches,
                    results: &results
                )
            }

        case let .glob(pattern):
            scanLineByLineUTF8(buffer: buffer, relativePath: relativePath, maxMatches: maxMatches, results: &results) { line in
                globMatches(pattern, line)
            }

        case let .unicodeLiteral(pattern, wholeWordRegex):
            autoreleasepool {
                scanLineByLineUTF8(buffer: buffer, relativePath: relativePath, maxMatches: maxMatches, results: &results) { line in
                    if let regex = wholeWordRegex {
                        return regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
                    }
                    return line.localizedCaseInsensitiveContains(pattern)
                }
            }
        }
    }

    private static func scanASCIILiteral(
        buffer: UnsafeBufferPointer<UInt8>,
        lowerNeedle: [UInt8],
        firstLower: UInt8,
        firstUpper: UInt8,
        wholeWord: Bool,
        relativePath: String,
        maxMatches: Int,
        results: inout [SearchMatchEntry]
    ) {
        let needleCount = lowerNeedle.count
        let bufferCount = buffer.count
        guard needleCount > 0, bufferCount >= needleCount, let base = buffer.baseAddress else { return }

        lowerNeedle.withUnsafeBufferPointer { needle in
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

            while searchPos <= lastPossibleStart, matchesAdded < maxMatches {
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

                if matched, wholeWord {
                    if searchPos > 0, isASCIIWordByte(base[searchPos - 1]) {
                        matched = false
                    } else if searchPos + needleCount < bufferCount, isASCIIWordByte(base[searchPos + needleCount]) {
                        matched = false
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
                    results.append(SearchMatchEntry(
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

    private static func scanRegex(
        buffer: UnsafeBufferPointer<UInt8>,
        wholeFile: NSRegularExpression,
        perLine: NSRegularExpression,
        relativePath: String,
        maxMatches: Int,
        results: inout [SearchMatchEntry]
    ) {
        guard let text = String(bytes: buffer, encoding: .utf8) else { return }
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        guard wholeFile.firstMatch(in: text, range: fullRange) != nil else { return }

        // File contains at least one match; scan lines directly via raw UTF-8 newline offsets
        // so regex semantics match per-line evaluation with zero NSArray allocation.
        scanLineByLineUTF8(buffer: buffer, relativePath: relativePath, maxMatches: maxMatches, results: &results) { line in
            perLine.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        }
    }

    private static func scanLineByLineUTF8(
        buffer: UnsafeBufferPointer<UInt8>,
        relativePath: String,
        maxMatches: Int,
        results: inout [SearchMatchEntry],
        predicate: (String) -> Bool
    ) {
        let count = buffer.count
        guard let base = buffer.baseAddress else { return }
        var lineStart = 0
        var lineNumber = 1
        var matchesAdded = 0

        while lineStart <= count, matchesAdded < maxMatches {
            let lineEnd = findLineEnd(base: base, from: lineStart, count: count)
            let trimmedEnd = (lineEnd > lineStart && base[lineEnd - 1] == 0x0D) ? lineEnd - 1 : lineEnd
            if let lineText = String(bytes: buffer[lineStart ..< trimmedEnd], encoding: .utf8),
               predicate(lineText)
            {
                results.append(SearchMatchEntry(
                    relativePath: relativePath,
                    line: lineNumber,
                    text: lineText
                ))
                matchesAdded += 1
            }
            if lineEnd >= count { break }
            lineStart = lineEnd + 1
            lineNumber += 1
        }
    }

    private static func matchesPath(_ pattern: String, value: String, regex: NSRegularExpression?) -> Bool {
        if let regex {
            return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
        if containsWildcard(pattern) {
            return globMatches(pattern, value)
        }
        return value.localizedCaseInsensitiveContains(pattern)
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

    @inline(__always)
    private static func isASCIIWordByte(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) // 0-9
            || (byte >= 65 && byte <= 90) // A-Z
            || (byte >= 97 && byte <= 122) // a-z
            || byte == 95 // _
    }

    @inline(__always)
    private static func isRegexMetaByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "."), UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "?"),
             UInt8(ascii: "^"), UInt8(ascii: "$"), UInt8(ascii: "{"), UInt8(ascii: "}"):
            true
        default:
            false
        }
    }

    @inline(__always)
    private static func isEscapedLiteralPunctuation(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "["), UInt8(ascii: "]"),
             UInt8(ascii: "{"), UInt8(ascii: "}"), UInt8(ascii: "."), UInt8(ascii: "*"),
             UInt8(ascii: "+"), UInt8(ascii: "?"), UInt8(ascii: "^"), UInt8(ascii: "$"),
             UInt8(ascii: "|"), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "-"),
             UInt8(ascii: "_"), UInt8(ascii: ":"):
            true
        default:
            false
        }
    }

    @inline(__always)
    private static func containsWildcard(_ pattern: String) -> Bool {
        pattern.contains("*") || pattern.contains("?") || pattern.contains("[")
    }

    private static func globMatches(_ pattern: String, _ path: String) -> Bool {
        let wildstar: UInt32 = 0x40
        let casefold: UInt32 = 0x10
        let flags = (pattern.contains("**") ? wildstar : 0) | casefold
        return pattern.withCString { patternCString in
            path.withCString { pathCString in
                repo_wildmatch(patternCString, pathCString, flags) == 0
            }
        }
    }
}
