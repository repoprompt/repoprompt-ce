import Foundation

/// Optional host-supplied index that rules files out of a content search before they are read.
/// Matching always stays here, so a filter can change the cost of a search but not its results.
package struct WorkspaceSearchCandidateFilter {
    /// Below this, reading the files costs no more than asking.
    static let minimumFileCount = 32

    private let candidates: @Sendable (_ paths: [String], _ needles: [String]) async throws -> [Int]?

    /// `candidates` returns positions in `paths` that may contain every needle, or nil when no index is configured.
    package init(candidates: @escaping @Sendable (_ paths: [String], _ needles: [String]) async throws -> [Int]?) {
        self.candidates = candidates
    }

    func callAsFunction(paths: [String], needles: [String]) async throws -> [Int]? {
        try await candidates(paths, needles)
    }

    /// Pieces every literal match must contain. Fuzzy matching lets spaces stretch, so split there.
    static func requiredNeedles(literal: String) -> [String] {
        literal.split(whereSeparator: \.isWhitespace).map(String.init).filter { $0.utf8.count >= 3 }
    }

    /// Literal runs that every match of `regex` must contain, or empty when that is not certain.
    static func requiredNeedles(regex: String) -> [String] {
        let chars = Array(regex.unicodeScalars)
        var needles: [String] = []
        var run = String.UnicodeScalarView()
        var depth = 0
        var i = 0

        func endRun() {
            if run.count >= 3 { needles.append(String(run)) }
            run.removeAll()
        }

        while i < chars.count {
            let c = chars[i]
            switch c {
            case "|":
                // A top-level alternative makes everything optional; inside a group it is skipped with the group.
                if depth == 0 { return [] }
            case "(":
                // Inline options, lookarounds and verbs can change the meaning of the whole pattern.
                if i + 1 < chars.count, chars[i + 1] == "?" || chars[i + 1] == "*" { return [] }
                endRun()
                depth += 1
            case ")":
                guard depth > 0 else { return [] }
                depth -= 1
            case "[":
                endRun()
                i += 1
                if i < chars.count, chars[i] == "^" { i += 1 }
                if i < chars.count, chars[i] == "]" { i += 1 }
                while i < chars.count, chars[i] != "]" {
                    if chars[i] == "[" { return [] }
                    if chars[i] == "\\" {
                        guard i + 1 < chars.count, chars[i + 1] != "Q", chars[i + 1] != "E" else { return [] }
                        i += 1
                    }
                    i += 1
                }
                guard i < chars.count else { return [] }
            case "*", "?":
                if !run.isEmpty { run.removeLast() }
                endRun()
            case "{":
                return []
            case "+", ".", "^", "$":
                endRun()
            case "\\":
                i += 1
                guard i < chars.count, chars[i].isASCII else { return [] }
                let escaped = chars[i]
                if "sSdDwWbBAzZhHvVRtnr".unicodeScalars.contains(escaped) {
                    endRun()
                } else if escaped.properties.isAlphabetic || ("0" ... "9").contains(escaped) {
                    return []
                } else if depth == 0 {
                    run.append(escaped)
                }
            default:
                if depth == 0 {
                    if c.isASCII, c.value > 0x20 { run.append(c) } else { endRun() }
                }
            }
            i += 1
        }
        guard depth == 0 else { return [] }
        endRun()
        return needles
    }
}
