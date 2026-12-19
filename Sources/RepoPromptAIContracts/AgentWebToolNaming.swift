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
        guard let raw = AgentToolNamePolicy.accepted(raw) else { return nil }
        let names = normalizedNameCandidates(raw)
        if names.contains(where: isWebSearchName) { return "search" }
        if names.contains(where: isWebReadName) { return "web_read" }
        return nil
    }

    package static func isWebSearchName(_ name: String) -> Bool {
        guard let name = AgentToolNamePolicy.accepted(name) else { return false }
        return switch normalizedName(name) {
        case "search", "web_search", "web_search_request", "google_web_search", "search_web", "websearch":
            true
        default:
            false
        }
    }

    package static func isWebReadName(_ name: String) -> Bool {
        guard let name = AgentToolNamePolicy.accepted(name) else { return false }
        return switch normalizedName(name) {
        case "webfetch", "web_fetch", "web_read", "read_web", "browser.open", "browser_open", "open_url",
             "read_url", "fetch_url", "web_page", "webpage", "read_web_page":
            true
        default:
            false
        }
    }

    package static func isExcludedNonWebName(raw: String?, normalized: String?) -> Bool {
        nameCandidates(rawToolName: raw, normalizedToolName: normalized).contains { name in
            switch normalizedName(name) {
            case "file_search", "filesearch", "grep", "mcp__repoprompt__file_search", "read_file", "readfile",
                 "get_code_structure", "get_file_tree", "mcp__repoprompt__read_file",
                 "mcp__repoprompt__get_code_structure", "mcp__repoprompt__get_file_tree":
                true
            default:
                false
            }
        }
    }

    package static func nameCandidates(rawToolName: String?, normalizedToolName: String?) -> [String] {
        var names: [String] = []
        if let rawToolName { names.append(contentsOf: normalizedNameCandidates(rawToolName)) }
        if let normalizedToolName { names.append(contentsOf: normalizedNameCandidates(normalizedToolName)) }
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    private static func normalizedNameCandidates(_ raw: String) -> [String] {
        guard let raw = AgentToolNamePolicy.accepted(raw) else { return [] }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let stripped = trimmed.replacingOccurrences(of: "mcp__RepoPrompt__", with: "")
        let normalized = normalizedName(stripped)
        var names = [normalized]
        if let suffix = normalized.split(separator: ".").last.map(String.init), suffix != normalized {
            names.append(suffix)
        }
        return names
    }

    private static func normalizedName(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }
}
