import Foundation

package enum AgentWebToolPayloadKeys {
    package static let wrapperKeys = ["input", "args", "arguments", "parameters", "params", "rawInput"]
    package static let resultWrapperKeys = ["result", "output", "response", "content"]
    package static let actionTypeKeys = ["type", "action_type", "actionType"]
    package static let urlTargetKeys = ["url", "uri", "href", "link", "page_url", "pageUrl", "source_url", "sourceUrl"]
    package static let refTargetKeys = ["ref", "ref_id", "refId", "page_ref", "pageRef"]
    package static let findKeys = ["pattern", "needle", "find", "find_text", "findText", "text_to_find", "textToFind", "phrase"]
    package static let operationKeys = ["op", "action", "operation"]
    package static let queryKeys = ["query", "q", "search_query", "searchQuery", "search_text", "searchText"]
    package static let queryListKeys = ["queries", "search_queries", "searchQueries"]
    package static let legacySearchQueryKeys = queryKeys + ["text", "value"]
    package static let compactScalarKeys = urlTargetKeys + refTargetKeys + findKeys + operationKeys
    package static let readResultMetadataKeys = [
        "status", "title", "page_title", "pageTitle", "summary", "description", "match_count", "matchCount",
        "total_matches", "totalMatches", "count"
    ]
}

package enum AgentWebToolCanonicalNames {
    package static func canonicalWebActionType(_ raw: String?) -> String? {
        guard let acceptedName = AgentToolNamePolicy.accepted(raw) else { return nil }
        let raw = acceptedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        switch raw {
        case "search":
            return "search"
        case "open_page", "openPage":
            return "open_page"
        case "find_in_page", "findInPage":
            return "find_in_page"
        default:
            return nil
        }
    }

    package static func canonicalToolCardName(_ raw: String?) -> String? {
        guard let raw, let normalized = normalizedCandidateRoot(raw) else { return nil }
        if isNormalizedWebSearchName(normalized) { return "search" }
        if isNormalizedWebReadName(normalized) { return "web_read" }
        if let component = lastDotComponent(of: normalized) {
            let suffix = normalizedName(component)
            if isNormalizedWebSearchName(suffix) { return "search" }
            if isNormalizedWebReadName(suffix) { return "web_read" }
        }
        return nil
    }

    package static func isWebSearchName(_ name: String) -> Bool {
        guard let name = AgentToolNamePolicy.accepted(name) else { return false }
        return isNormalizedWebSearchName(normalizedName(name))
    }

    package static func isWebReadName(_ name: String) -> Bool {
        guard let name = AgentToolNamePolicy.accepted(name) else { return false }
        return isNormalizedWebReadName(normalizedName(name))
    }

    package static func isExcludedNonWebName(raw: String?, normalized: String?) -> Bool {
        if let raw, let root = normalizedCandidateRoot(raw) {
            if isNormalizedExcludedNonWebName(root) { return true }
            if let suffix = lastDotComponent(of: root), isNormalizedExcludedNonWebName(normalizedName(suffix)) { return true }
        }
        if let normalized, let root = normalizedCandidateRoot(normalized) {
            if isNormalizedExcludedNonWebName(root) { return true }
            if let suffix = lastDotComponent(of: root), isNormalizedExcludedNonWebName(normalizedName(suffix)) { return true }
        }
        return false
    }

    package static func nameCandidates(rawToolName: String?, normalizedToolName: String?) -> [String] {
        var names: [String] = []
        if let rawToolName { names.append(contentsOf: normalizedNameCandidates(rawToolName)) }
        if let normalizedToolName { names.append(contentsOf: normalizedNameCandidates(normalizedToolName)) }
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    private static func isNormalizedWebSearchName(_ normalized: String) -> Bool {
        switch normalized {
        case "search", "web_search", "web_search_request", "google_web_search", "search_web", "websearch":
            true
        default:
            false
        }
    }

    private static func isNormalizedWebReadName(_ normalized: String) -> Bool {
        switch normalized {
        case "webfetch", "web_fetch", "web_read", "read_web", "browser.open", "browser_open", "open_url",
             "read_url", "fetch_url", "web_page", "webpage", "read_web_page":
            true
        default:
            false
        }
    }

    private static func isNormalizedExcludedNonWebName(_ normalized: String) -> Bool {
        switch normalized {
        case "file_search", "filesearch", "grep", "mcp__repoprompt__file_search", "read_file", "readfile",
             "get_code_structure", "get_file_tree", "mcp__repoprompt__read_file",
             "mcp__repoprompt__get_code_structure", "mcp__repoprompt__get_file_tree":
            true
        default:
            false
        }
    }

    private static func normalizedNameCandidates(_ raw: String) -> [String] {
        guard let normalized = normalizedCandidateRoot(raw) else { return [] }
        var names = [normalized]
        if let suffix = lastDotComponent(of: normalized), suffix != normalized {
            names.append(suffix)
        }
        return names
    }

    private static func normalizedCandidateRoot(_ raw: String) -> String? {
        guard let raw = AgentToolNamePolicy.accepted(raw) else { return nil }
        if let ascii = fastNormalizedASCII(raw, stripRepoPromptPrefix: true) {
            return ascii.isEmpty ? nil : ascii
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let stripped = trimmed.replacingOccurrences(of: "mcp__RepoPrompt__", with: "")
        return normalizedName(stripped)
    }

    private static func lastDotComponent(of normalized: String) -> String? {
        let utf8 = normalized.utf8
        guard utf8.contains(UInt8(ascii: ".")) else { return nil }
        if utf8.contains(where: { $0 >= 0x80 }) {
            // Split on complete Characters, including when a dot is part of a grapheme.
            return normalized.split(separator: ".").last.map(String.init)
        }
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != UInt8(ascii: ".") { break }
            end = prev
        }
        guard end > utf8.startIndex else { return nil }
        var start = end
        while start > utf8.startIndex {
            let prev = utf8.index(before: start)
            if utf8[prev] == UInt8(ascii: ".") { break }
            start = prev
        }
        if start == utf8.startIndex, end == utf8.endIndex {
            return nil
        }
        return String(normalized[start ..< end])
    }

    private static func normalizedName(_ raw: String) -> String {
        if let ascii = fastNormalizedASCII(raw, stripRepoPromptPrefix: false) {
            return ascii
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    /// Single-pass ASCII normalizer avoiding Foundation NSString bridging and regex/replace allocations.
    /// Returns `nil` for non-ASCII inputs or inputs containing mid-string `"mcp__RepoPrompt__"` so
    /// callers fall back to the exact Foundation path.
    private static func fastNormalizedASCII(_ raw: String, stripRepoPromptPrefix: Bool) -> String? {
        let utf8 = raw.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        var hasCapitalR = false
        for byte in utf8 {
            if byte >= 0x80 { return nil }
            if byte == UInt8(ascii: "R") { hasCapitalR = true }
        }
        while start < end, isASCIIWhitespace(utf8[start]) {
            start = utf8.index(after: start)
        }
        while end > start {
            let prev = utf8.index(before: end)
            if !isASCIIWhitespace(utf8[prev]) { break }
            end = prev
        }
        if start == end { return "" }

        if stripRepoPromptPrefix, hasCapitalR {
            let slice = raw[start ..< end]
            if slice.hasPrefix("mcp__RepoPrompt__") {
                start = utf8.index(start, offsetBy: 17)
                // Re-trim in case the stripped suffix had leading whitespace.
                while start < end, isASCIIWhitespace(utf8[start]) {
                    start = utf8.index(after: start)
                }
                if raw[start ..< end].contains("mcp__RepoPrompt__") {
                    return nil
                }
            } else if slice.contains("mcp__RepoPrompt__") {
                return nil
            }
        }

        var needsRewrite = (start != utf8.startIndex || end != utf8.endIndex)
        if !needsRewrite {
            var idx = start
            while idx < end {
                let b = utf8[idx]
                if (b >= 65 && b <= 90) || b == UInt8(ascii: "-") || b == UInt8(ascii: " ") {
                    needsRewrite = true
                    break
                }
                idx = utf8.index(after: idx)
            }
        }
        if !needsRewrite {
            return raw
        }
        var buffer: [UInt8] = []
        buffer.reserveCapacity(utf8.distance(from: start, to: end))
        var idx = start
        while idx < end {
            let b = utf8[idx]
            if b >= 65 && b <= 90 {
                buffer.append(b + 32)
            } else if b == UInt8(ascii: "-") || b == UInt8(ascii: " ") {
                buffer.append(UInt8(ascii: "_"))
            } else {
                buffer.append(b)
            }
            idx = utf8.index(after: idx)
        }
        return String(decoding: buffer, as: UTF8.self)
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }
}
