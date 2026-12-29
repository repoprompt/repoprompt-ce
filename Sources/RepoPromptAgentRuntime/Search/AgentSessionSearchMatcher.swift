import Foundation
import RepoPromptDomainRuntime

/// Shared, pure Agent-session search primitives used by the sidebar and Cmd-K HUD.
///
/// The matcher is intentionally string-in / score-out: callers decide how to map
/// their view models into fields and how to present matches. This keeps the
/// search backend reusable without coupling it to SwiftUI row types or actors.
package struct AgentSessionSearchQuery: Equatable {
    package let rawValue: String
    /// Free-text tokens. Facet tokens (`is:pinned`, `group:<name>`) are parsed out of here.
    package let tokens: [String]
    package let normalizedTokens: [String]
    /// `is:pinned`: only pinned sessions match.
    package var requiresPinned = false
    /// `group:<name>` (quote names with spaces: `group:"My lanes"`), normalized.
    package var groupFacets: [String] = []

    package init(
        rawValue: String,
        tokens: [String],
        normalizedTokens: [String],
        requiresPinned: Bool = false,
        groupFacets: [String] = []
    ) {
        self.rawValue = rawValue
        self.tokens = tokens
        self.normalizedTokens = normalizedTokens
        self.requiresPinned = requiresPinned
        self.groupFacets = groupFacets
    }

    package var isEmpty: Bool {
        normalizedTokens.isEmpty && !hasFacets
    }

    package var hasFacets: Bool {
        requiresPinned || !groupFacets.isEmpty
    }

    package static func parse(_ rawValue: String?) -> AgentSessionSearchQuery {
        let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var textTokens: [String] = []
        var requiresPinned = false
        var groupFacets: [String] = []
        var pendingGroup = false
        for token in Self.tokenize(trimmed) {
            let lowered = token.lowercased()
            if pendingGroup {
                pendingGroup = false
                groupFacets.append(AgentSessionSearchNormalizer.normalize(token))
            } else if lowered == "is:pinned" {
                requiresPinned = true
            } else if lowered == "group:" {
                // `group:"Two words"` tokenizes as `group:` followed by the quoted name.
                pendingGroup = true
            } else if lowered.hasPrefix("group:") {
                groupFacets.append(AgentSessionSearchNormalizer.normalize(String(token.dropFirst("group:".count))))
            } else {
                textTokens.append(token)
            }
        }
        return AgentSessionSearchQuery(
            rawValue: trimmed,
            tokens: textTokens,
            normalizedTokens: textTokens.map(AgentSessionSearchNormalizer.normalize),
            requiresPinned: requiresPinned,
            groupFacets: groupFacets
        )
    }

    package static func tokenize(_ query: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuote = false

        for character in query {
            if character == "\"" {
                appendToken(&tokens, current)
                current = ""
                inQuote.toggle()
            } else if character.isWhitespace, !inQuote {
                appendToken(&tokens, current)
                current = ""
            } else {
                current.append(character)
            }
        }
        appendToken(&tokens, current)
        return tokens
    }

    private static func appendToken(_ tokens: inout [String], _ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            tokens.append(trimmed)
        }
    }
}

package enum AgentSessionSearchFieldKind: Int, Equatable {
    case title
    case primary
    case status
    case model
    case worktree
    case secondary
    case path
    case identifier

    package var baseScore: Int {
        switch self {
        case .title: 1000
        case .primary: 850
        case .model: 720
        case .worktree: 680
        case .status: 620
        case .secondary: 520
        case .path: 380
        case .identifier: 300
        }
    }
}

package struct AgentSessionSearchField: Equatable {
    package let text: String
    package let normalizedText: String
    package let kind: AgentSessionSearchFieldKind

    package init(_ text: String?, kind: AgentSessionSearchFieldKind) {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.text = trimmed
        normalizedText = AgentSessionSearchNormalizer.normalize(trimmed)
        self.kind = kind
    }

    package var isEmpty: Bool {
        normalizedText.isEmpty
    }
}

package struct AgentSessionSearchFields: Equatable {
    package static let empty = AgentSessionSearchFields(fields: [])

    package let fields: [AgentSessionSearchField]
    /// Facet: the row is pinned (`is:pinned`).
    package private(set) var isPinned = false
    /// Facet: normalized sidebar group (`group:<name>`).
    package private(set) var normalizedGroup: String?

    package func withFacets(isPinned: Bool, group: String?) -> AgentSessionSearchFields {
        var copy = self
        copy.isPinned = isPinned
        copy.normalizedGroup = group.map(AgentSessionSearchNormalizer.normalize)
        return copy
    }

    package init(fields: [AgentSessionSearchField]) {
        self.fields = fields.filter { !$0.isEmpty }
    }

    package init(
        title: String?,
        primary: [String?] = [],
        status: [String?] = [],
        model: [String?] = [],
        worktree: [String?] = [],
        secondary: [String?] = [],
        path: [String?] = [],
        identifier: [String?] = []
    ) {
        var fields: [AgentSessionSearchField] = []
        fields.append(AgentSessionSearchField(title, kind: .title))
        fields.append(contentsOf: primary.map { AgentSessionSearchField($0, kind: .primary) })
        fields.append(contentsOf: status.map { AgentSessionSearchField($0, kind: .status) })
        fields.append(contentsOf: model.map { AgentSessionSearchField($0, kind: .model) })
        fields.append(contentsOf: worktree.map { AgentSessionSearchField($0, kind: .worktree) })
        fields.append(contentsOf: secondary.map { AgentSessionSearchField($0, kind: .secondary) })
        fields.append(contentsOf: path.map { AgentSessionSearchField($0, kind: .path) })
        fields.append(contentsOf: identifier.map { AgentSessionSearchField($0, kind: .identifier) })
        self.init(fields: fields)
    }
}

package struct AgentSessionSearchScore: Comparable, Equatable {
    package let value: Int

    package init(value: Int) {
        self.value = value
    }

    package static func < (lhs: AgentSessionSearchScore, rhs: AgentSessionSearchScore) -> Bool {
        lhs.value < rhs.value
    }
}

package extension AgentSessionRunState {
    var searchLabel: String {
        switch self {
        case .idle: "Idle"
        case .running: "Running"
        case .waitingForUser: "Needs input"
        case .waitingForQuestion: "Question"
        case .waitingForApproval: "Approval"
        case .completed: "Done"
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        }
    }
}

package enum AgentSessionSearchMatcher {
    package static func score(
        query: AgentSessionSearchQuery,
        fields: AgentSessionSearchFields
    ) -> AgentSessionSearchScore? {
        guard !query.isEmpty else { return AgentSessionSearchScore(value: 0) }
        if query.requiresPinned, !fields.isPinned { return nil }
        for group in query.groupFacets where fields.normalizedGroup != group {
            return nil
        }
        guard !query.normalizedTokens.isEmpty else { return AgentSessionSearchScore(value: 0) }
        guard !fields.fields.isEmpty else { return nil }

        var total = 0
        for token in query.normalizedTokens {
            guard let tokenScore = bestScore(for: token, fields: fields.fields) else { return nil }
            total += tokenScore
        }
        return AgentSessionSearchScore(value: total)
    }

    package static func matches(query: AgentSessionSearchQuery, fields: AgentSessionSearchFields) -> Bool {
        score(query: query, fields: fields) != nil
    }

    private static func bestScore(for token: String, fields: [AgentSessionSearchField]) -> Int? {
        var best: Int?
        for field in fields {
            guard let score = score(token: token, field: field) else { continue }
            if best == nil || score > best! {
                best = score
            }
        }
        return best
    }

    private static func score(token: String, field: AgentSessionSearchField) -> Int? {
        let text = field.normalizedText
        guard !token.isEmpty, !text.isEmpty else { return nil }
        let base = field.kind.baseScore
        if text == token {
            return base + 80
        }
        if text.hasPrefix(token) {
            return base + 60
        }
        if wordPrefixes(in: text).contains(where: { $0.hasPrefix(token) }) {
            return base + 40
        }
        if text.contains(token) {
            return base + 10
        }
        return nil
    }

    private static func wordPrefixes(in normalizedText: String) -> [Substring] {
        normalizedText.split { character in
            !(character.isLetter || character.isNumber)
        }
    }
}

package enum AgentSessionSearchNormalizer {
    package static func normalize(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
