import Foundation

/// Parses advertised Google Antigravity compound model identifiers (such as `gemini-4-neon-high`
/// or `claude-opus-5-5-medium`) into base model, effort token, quota group, and usage peer class.
///
/// Antigravity models are 100% dynamically discovered; this type only classifies advertised IDs
/// and never synthesizes executable targets.
package struct AntigravityModelSpecifier: Equatable {
    package static let knownEffortSuffixes: [(suffix: String, effort: String)] = [
        ("-xhigh", "xhigh"),
        ("-high", "high"),
        ("-medium", "medium"),
        ("-low", "low")
    ]

    package let rawModel: String?
    package let baseModel: String?
    package let effortRaw: String?

    package init(raw: String?) {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "default"
        else {
            rawModel = nil
            baseModel = nil
            effortRaw = nil
            return
        }
        rawModel = trimmed
        let lowered = trimmed.lowercased()
        for (suffix, effort) in Self.knownEffortSuffixes where lowered.hasSuffix(suffix) {
            let candidate = String(trimmed.dropLast(suffix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty {
                baseModel = candidate
                effortRaw = effort
                return
            }
        }
        baseModel = trimmed
        effortRaw = nil
    }

    /// Native `agy usage --json` quota group that governs this model, or `nil` when unknown.
    package var quotaGroup: String? {
        guard let lowered = baseModel?.lowercased() else { return nil }
        if lowered.hasPrefix("claude-") || lowered.hasPrefix("gpt-") {
            return "3p"
        }
        if lowered.hasPrefix("gemini-") {
            if lowered.contains("argon") {
                return "gemini-argon-wtu"
            }
            return "gemini"
        }
        return nil
    }

    /// Stable cross-provider quota pool identifier (`antigravity:gemini`, `antigravity:3p`, etc.).
    package var quotaPoolID: String? {
        quotaGroup.map { "antigravity:\($0)" }
    }

    /// Comparable capability tier for usage balancing, or `nil` for specialized/unknown models
    /// (such as orchestrators or unrecognized IDs) that must not be auto-substituted.
    package var usagePeerClass: String? {
        guard let lowered = baseModel?.lowercased() else { return nil }
        if lowered.contains("orchestrator") {
            return nil
        }
        if lowered.hasPrefix("gemini-") {
            if lowered.contains("argon") { return nil }
            if lowered.contains("carbon") { return "frontier" }
            if lowered.contains("neon") { return "strong" }
            if lowered.contains("helium") { return "balanced" }
            if lowered.contains("hydrogen") { return "light" }
            return nil
        }
        if lowered.hasPrefix("claude-") {
            if lowered.contains("fable") || lowered.contains("mythos") { return "frontier" }
            if lowered.contains("opus") { return "strong" }
            if lowered.contains("sonnet") { return "balanced" }
            if lowered.contains("haiku") { return "light" }
            return nil
        }
        return nil
    }
}

/// Canonical ordered effort ladder shared across Codex, Claude, and Antigravity so cross-provider
/// usage balancing clamps to the nearest supported effort rather than dropping valid peers.
package enum AgentEffortLadder {
    package static let orderedLevels: [String] = [
        "none",
        "minimal",
        "low",
        "medium",
        "high",
        "xhigh",
        "max",
        "ultra",
        "persistent"
    ]

    package static func normalize(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty
        else { return nil }
        switch trimmed {
        case "x-high": return "xhigh"
        case "maximum": return "max"
        default: return trimmed
        }
    }

    /// Returns the exact matching effort from `supported`, or the closest effort on the ladder
    /// (breaking equidistant ties downward for predictable cost/latency).
    package static func nearestMatch(to requested: String?, among supported: [String]) -> String? {
        guard !supported.isEmpty else { return nil }
        guard let target = normalize(requested) else { return nil }
        let normalizedSupported = supported.compactMap { original -> (original: String, normalized: String)? in
            guard let norm = normalize(original) else { return nil }
            return (original, norm)
        }
        if let exact = normalizedSupported.first(where: { $0.normalized == target }) {
            return exact.original
        }
        guard let targetRank = orderedLevels.firstIndex(of: target) else { return nil }
        var best: (original: String, distance: Int, rank: Int)?
        for candidate in normalizedSupported {
            guard let rank = orderedLevels.firstIndex(of: candidate.normalized) else { continue }
            let distance = abs(rank - targetRank)
            if let current = best {
                if distance < current.distance || (distance == current.distance && rank < current.rank) {
                    best = (candidate.original, distance, rank)
                }
            } else {
                best = (candidate.original, distance, rank)
            }
        }
        return best?.original
    }
}
