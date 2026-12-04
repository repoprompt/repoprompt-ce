import Foundation
import RepoPromptShared

/// Pure tool-name and server-identifier normalization for RepoPrompt MCP tools
/// and the reserved Computer Use companion server.
public enum RepoPromptToolNameResolver: Sendable {
    public static let repoPromptMCPServerName = RepoPromptMCPServerConfiguration.defaultServerName

    /// Reserved, app-provisioned Computer Use companion MCP server name.
    public static let computerUseMCPServerName = "computer-use"

    public static let repoPromptToolNames: Set<String> = Set(MCPDomainToolCatalog.orderedToolNames).union(["ask_user_question"])

    private static let repoPromptServerIdentifiers: Set<String> = [
        repoPromptMCPServerName.lowercased(),
        RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName.lowercased()
    ]

    private struct Resolution {
        let normalizedName: String
        let canonicalName: String?
        let hasExplicitServerPrefix: Bool
    }

    public static func trimmedLowercasedToolName(_ rawName: String?) -> String? {
        guard let rawName else { return nil }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.lowercased()
    }

    public static func stripFunctionsPrefix(from rawName: String) -> String {
        var normalized = rawName
        while normalized.hasPrefix("functions.") {
            normalized = String(normalized.dropFirst("functions.".count))
        }
        return normalized
    }

    private static func stripExplicitRepoPromptPrefix(from rawName: String) -> (normalized: String, explicit: Bool) {
        for name in [repoPromptMCPServerName, RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName] {
            let server = name.lowercased()
            let explicitPrefixes = [
                "mcp__\(server)__",
                "mcp_\(server)__",
                "\(server)__",
                "\(server)_"
            ]
            for prefix in explicitPrefixes where rawName.hasPrefix(prefix) {
                return (String(rawName.dropFirst(prefix.count)), true)
            }
        }
        return (rawName, false)
    }

    private static func canonicalRepoPromptToolAlias(for normalizedName: String) -> String? {
        guard repoPromptToolNames.contains(normalizedName) else { return nil }
        switch normalizedName {
        case "ask_user", "ask_user_question":
            return "ask_user"
        default:
            return normalizedName
        }
    }

    private static func resolve(_ rawName: String?) -> Resolution? {
        guard let lowered = trimmedLowercasedToolName(rawName) else { return nil }
        let withoutFunctions = stripFunctionsPrefix(from: lowered)
        let explicit = stripExplicitRepoPromptPrefix(from: withoutFunctions)
        let normalizedName = explicit.normalized
        let canonicalName = canonicalRepoPromptToolAlias(for: normalizedName)
        return Resolution(
            normalizedName: normalizedName,
            canonicalName: canonicalName,
            hasExplicitServerPrefix: explicit.explicit && canonicalName != nil
        )
    }

    public static func normalizedRepoPromptToolName(_ rawName: String) -> String {
        resolve(rawName)?.normalizedName
            ?? rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func canonicalRepoPromptToolName(_ rawName: String?) -> String? {
        resolve(rawName)?.canonicalName
    }

    public static func canonicalRepoPromptAskUserToolName(_ rawName: String?) -> String? {
        guard canonicalRepoPromptToolName(rawName) == "ask_user" else { return nil }
        return "ask_user"
    }

    public static func isRepoPromptAskUserToolName(_ rawName: String?) -> Bool {
        canonicalRepoPromptAskUserToolName(rawName) != nil
    }

    public static func isRepoPromptToolName(_ rawName: String) -> Bool {
        resolve(rawName)?.canonicalName != nil
    }

    /// Returns true when the tool name is a known RepoPrompt tool, regardless of whether it
    /// still carries a server prefix or has already been normalized to a plain name like `read_file`.
    public static func isRepoPromptToolNameAfterNormalization(_ rawName: String?) -> Bool {
        canonicalRepoPromptToolName(rawName) != nil
    }

    /// Returns true only when the tool name explicitly carries a RepoPrompt server prefix.
    /// This intentionally excludes plain tool names like `read_file`.
    public static func isRepoPromptToolNameWithServerPrefix(_ rawName: String) -> Bool {
        resolve(rawName)?.hasExplicitServerPrefix ?? false
    }

    public static func isRepoPromptServerIdentifier(_ rawValue: String?) -> Bool {
        guard let rawValue else { return false }
        let lowered = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return false }
        // Exact match only: a substring check would let look-alike servers such as
        // `NotRepoPromptCE` borrow RepoPrompt provenance for auto-approval.
        return repoPromptServerIdentifiers.contains(lowered)
    }

    public static func isComputerUseServerIdentifier(_ rawValue: String) -> Bool {
        rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: "-") == computerUseMCPServerName
    }

    /// Reserved app-owned identities must never be populated from user-controlled definitions.
    public static func isReservedMCPServerIdentifier(_ rawValue: String) -> Bool {
        isRepoPromptServerIdentifier(rawValue) || isComputerUseServerIdentifier(rawValue)
    }

    /// Returns the unqualified tool name when `rawName` is qualified with the reserved
    /// Computer Use companion server (`mcp__computer-use__<tool>`). Transcript-side
    /// normalization rewrites `-` to `_`, so the `mcp__computer_use__` form is also accepted.
    public static func computerUseCompanionToolName(_ rawName: String?) -> String? {
        guard let name = trimmedLowercasedToolName(rawName) else { return nil }
        guard name.hasPrefix("mcp__") else { return nil }
        let remainder = name.dropFirst("mcp__".count)
        guard let separator = remainder.range(of: "__"),
              separator.lowerBound > remainder.startIndex
        else { return nil }
        let server = remainder[..<separator.lowerBound]
        let tool = remainder[separator.upperBound...]
        let isCompanionServer = isComputerUseServerIdentifier(String(server))
        guard !tool.isEmpty, isCompanionServer else { return nil }
        return String(tool)
    }

    /// True when the tool name is qualified with the reserved Computer Use companion
    /// server, in either the raw or the `-`→`_`-normalized prefix form.
    public static func isComputerUseCompanionToolName(_ rawName: String?) -> Bool {
        computerUseCompanionToolName(rawName) != nil
    }
}

/// Shared size ceilings for generated diff payloads across ACP providers and transcript persistence.
public enum AgentToolDiffLimits: Sendable {
    public static let generatedDiffInputBytesLimit = 16384
    public static let generatedDiffInputLineLimit = 800
    /// agy ACP 1.5.17 truncates model-facing prompt text after 192,000 UTF-8 bytes.
    public static let antigravityMaximumPromptTextBytes = 192_000
}

/// Pure UTF-8 / grapheme-aligned middle-truncation helper shared across token accounting and transcript policies.
public enum TextMiddleTruncation: Sendable {
    /// Middle-truncate text that exceeds `maxTokens`, keeping equal halves from head and tail
    /// with a marker inserted between them. Deterministic and idempotent.
    ///
    /// Uses a simple 4-bytes-per-token heuristic. Cut points are aligned to grapheme
    /// cluster boundaries to avoid splitting characters.
    public static func middleTruncate(
        text: String,
        maxTokens: Int,
        marker: String = "\n\n[content truncated]\n\n"
    ) -> String {
        let textBytes = text.utf8.count
        guard textBytes / 4 > maxTokens else { return text }

        let maxBytes = maxTokens * 4
        let markerBytes = marker.utf8.count
        let contentBytes = max(0, maxBytes - markerBytes)
        guard contentBytes > 0 else { return marker }

        let headBytes = contentBytes / 2
        let tailBytes = contentBytes - headBytes

        // Find grapheme-safe cut points via the UTF-8 view.
        // Walk backward/forward when a byte offset lands inside a multi-byte cluster.
        let utf8 = text.utf8
        let headEnd = utf8.index(utf8.startIndex, offsetBy: min(headBytes, utf8.count))
        let headCut = alignedIndex(headEnd, in: text, direction: .backward)

        let tailStart = utf8.index(utf8.endIndex, offsetBy: -min(tailBytes, utf8.count))
        let tailCut = alignedIndex(tailStart, in: text, direction: .forward)

        let head = text[text.startIndex ..< headCut]
        let tail = text[tailCut ..< text.endIndex]
        return String(head) + marker + String(tail)
    }

    private enum AlignDirection { case forward, backward }

    /// Walk a UTF-8 index backward or forward until it aligns to a grapheme cluster boundary.
    private static func alignedIndex(
        _ utf8Index: String.UTF8View.Index,
        in text: String,
        direction: AlignDirection
    ) -> String.Index {
        let utf8 = text.utf8
        var cursor = utf8Index
        switch direction {
        case .backward:
            while cursor > utf8.startIndex {
                if let aligned = String.Index(cursor, within: text) { return aligned }
                cursor = utf8.index(before: cursor)
            }
            return text.startIndex
        case .forward:
            while cursor < utf8.endIndex {
                if let aligned = String.Index(cursor, within: text) { return aligned }
                cursor = utf8.index(after: cursor)
            }
            return text.endIndex
        }
    }
}
