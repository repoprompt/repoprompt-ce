import Foundation

package struct AgentSessionSelectionCapabilities: Equatable {
    package let allowedAgentRawValues: [String]
    package let allowedModelRawValues: [String]
    package let allowedReasoningEffortRawValues: [String]
    package let resolvedModelRaw: String
    package let resolvedReasoningEffortRaw: String?
    package let isMutable: Bool
    package let agentUnavailableReason: String?
    package let selectionUnavailableReason: String?

    package init(
        allowedAgentRawValues: [String],
        allowedModelRawValues: [String],
        allowedReasoningEffortRawValues: [String],
        resolvedModelRaw: String,
        resolvedReasoningEffortRaw: String?,
        isMutable: Bool,
        agentUnavailableReason: String?,
        selectionUnavailableReason: String?
    ) {
        self.allowedAgentRawValues = allowedAgentRawValues
        self.allowedModelRawValues = allowedModelRawValues
        self.allowedReasoningEffortRawValues = allowedReasoningEffortRawValues
        self.resolvedModelRaw = resolvedModelRaw
        self.resolvedReasoningEffortRaw = resolvedReasoningEffortRaw
        self.isMutable = isMutable
        self.agentUnavailableReason = agentUnavailableReason
        self.selectionUnavailableReason = selectionUnavailableReason
    }
}

package struct AgentSessionResolvedConfiguration: Equatable {
    package let agentRaw: String
    package let modelRaw: String
    package let reasoningEffortRaw: String?

    package init(
        agentRaw: String,
        modelRaw: String,
        reasoningEffortRaw: String?
    ) {
        self.agentRaw = agentRaw
        self.modelRaw = modelRaw
        self.reasoningEffortRaw = reasoningEffortRaw
    }
}

/// Immutable observations from one synchronous binding census. Never retain these across an
/// await or mutation as an authority proof; each operation must take a fresh census.
package enum AgentModeAuthoritativeLiveSessionState: Equatable {
    case notFound
    case idle
    case running
    case ambiguous
}

package struct AgentModeDeletedSessionCleanupResult: Equatable {
    package let affectedTabIDs: Set<UUID>
    package let clearedComposeTabIDs: Set<UUID>
    package let clearedStashedTabIDs: Set<UUID>

    package init(
        affectedTabIDs: Set<UUID>,
        clearedComposeTabIDs: Set<UUID>,
        clearedStashedTabIDs: Set<UUID>
    ) {
        self.affectedTabIDs = affectedTabIDs
        self.clearedComposeTabIDs = clearedComposeTabIDs
        self.clearedStashedTabIDs = clearedStashedTabIDs
    }
}

/// Source execution authority captured by Handoff before any suspension. `sourceSessionID` pins
/// the exact source incarnation so later revalidation never rediscovers bindings from another one.
package struct AgentModeHandoffSourceWorktreeSnapshot: Equatable {
    package let sourceSessionID: UUID?
    package let bindings: [AgentSessionWorktreeBinding]

    package init(
        sourceSessionID: UUID?,
        bindings: [AgentSessionWorktreeBinding]
    ) {
        self.sourceSessionID = sourceSessionID
        self.bindings = bindings
    }
}

package struct AgentModeMCPSessionTargetDiscardAuthority: Equatable {
    package let authorityID: UUID
    package let workspaceID: UUID?

    package init(
        authorityID: UUID,
        workspaceID: UUID?
    ) {
        self.authorityID = authorityID
        self.workspaceID = workspaceID
    }
}

/// Pure FS-delta path relevance filter for workspace skill catalogs.
package enum AgentSkillCatalogPathFilter {
    /// Returns `true` when `relativePath` could affect workspace skill discovery:
    /// - Any `SKILL.md` under `.agents/skills/` or `.claude/skills/`
    /// - Any immediate child directory of those roots (depth == 1, catching directory add/remove
    ///   when the `SKILL.md` delta may arrive separately or be coalesced away)
    /// - Any immediate child file/directory under `.claude/commands/` or `.agents/slash/`
    package static func isRelevant(relativePath: String) -> Bool {
        let lower = (
            relativePath.hasPrefix("/")
                ? String(relativePath.dropFirst())
                : relativePath
        ).lowercased()

        let skillPrefixes = [".agents/skills/", ".claude/skills/"]
        for prefix in skillPrefixes {
            guard lower.hasPrefix(prefix) else { continue }

            if lower.hasSuffix("/skill.md") {
                return true
            }

            let remainder = String(lower.dropFirst(prefix.count))
            let slashCount = remainder.count(where: { $0 == "/" })
            if slashCount == 0, !remainder.isEmpty {
                return true
            }
        }

        let legacyPrefixes = [".claude/commands/", ".agents/slash/"]
        for prefix in legacyPrefixes {
            guard lower.hasPrefix(prefix) else { continue }

            let remainder = String(lower.dropFirst(prefix.count))
            if !remainder.contains("/"), !remainder.isEmpty {
                return true
            }
        }

        return false
    }
}

/// Pure batch-size policy for restored sidebar rows.
package enum AgentSessionSidebarRestorePolicy {
    package static func batchSize(forPersistedTabCount count: Int) -> Int {
        max(count, 1)
    }
}
