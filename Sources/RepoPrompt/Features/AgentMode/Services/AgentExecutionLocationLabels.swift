import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptVCS

/// Formats binding metadata without checking checkout availability.
enum AgentWorktreeLabelFormatter {
    @MainActor
    static func label(for summary: AgentSessionWorktreeBindingSummary) -> String {
        let identity = GlobalSettingsStore.shared.resolvedWorktreeVisualIdentity(
            repositoryID: summary.repositoryID, worktreeID: summary.worktreeID, fallbackLabel: summary.visualLabel
        )
        return displayLabel(rawLabel(for: summary, resolvedIdentity: identity))
    }

    static func displayLabel(_ rawLabel: String) -> String {
        GitWorktreeDisplayLabelHumanizer.displayLabel(for: rawLabel) ?? rawLabel
    }

    static func rawLabel(for summary: AgentSessionWorktreeBindingSummary, resolvedIdentity: WorktreeVisualIdentity) -> String {
        let candidates = [summary.visualLabel, resolvedIdentity.label, summary.worktreeName, summary.branch]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        let worktreeID = summary.worktreeID.trimmingCharacters(in: .whitespacesAndNewlines)
        // Durable IDs look like `wt_<hash>`; keep a short, stable tail.
        return worktreeID.isEmpty ? "worktree" : String(worktreeID.suffix(8))
    }
}

/// Names the endpoint's primary-root worktree or falls back to its workspace's main checkout.
/// This label is UI-only and never enters an agent-facing snapshot, inventory, or prompt.
enum AgentMonitorLocationLabelFormatter {
    static func label(worktreeLabel: String?, workspaceName: String?) -> String {
        if let worktree = worktreeLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !worktree.isEmpty {
            return worktree
        }
        guard let workspace = workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines), !workspace.isEmpty else {
            return "main"
        }
        return "\(workspace) (main)"
    }
}
