import Foundation
import RepoPromptAgentRuntime

// MARK: - SystemPromptService entry point

extension SystemPromptService {
    /// Canonical oversight supplement for one accepted outbound turn.
    ///
    /// This is additive per-turn context. It does **not** modify the static `agentModePrompt` base
    /// instructions, which resumed Codex/ACP/Claude-native threads cannot refresh without a restart.
    ///
    /// Emptiness alone cannot tell a terminal revocation apart from a reversible suspension — that
    /// needs to know whether the observer is currently barred from being told about its links at all,
    /// which only `AgentSessionLinkPromptSupplementDecision.decide(...)` is given. This convenience
    /// entry point has no eligibility context, so it renders the terminal notice for an empty
    /// inventory; production dispatch goes through the claim store and can emit `.suspension`.
    ///
    /// **Do not wire this into a dispatch path.** Rendering from an inventory alone is exactly the
    /// defect the eligibility bit was introduced to fix: a suppressed observer whose effective
    /// inventory was collapsed to empty would be handed "you are no longer overseeing any session"
    /// and told to re-add through Oversee, while its grants are live and its ineligibility — not a
    /// revocation — is what emptied the list. It has no production callers and must not acquire one;
    /// `AgentModeViewModel.agentSessionLinkPromptClaim(for:dispatchID:)` is the only supported entry.
    static func agentSessionLinkTurnPrompt(
        inventory: AgentSessionLinkPromptInventory,
        toolReference: String,
        revision: UInt64
    ) -> String {
        let kind: AgentSessionLinkPromptSupplementKind = inventory.isEmpty ? .revocation : .inventory
        let aligned = AgentSessionLinkPromptInventory(
            observerSessionID: inventory.observerSessionID,
            linkSetRevision: revision,
            items: inventory.items
        )
        return AgentSessionLinkPrompts.render(
            kind: kind,
            inventory: aligned,
            toolReference: toolReference
        )
    }
}
