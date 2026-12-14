import Foundation
import RepoPromptDomainRuntime

/// Restart recovery contains only local input, never expanded provider instructions.
package struct AgentQueuedDraft: Codable, Equatable {
    package let text: String
    package let tags: [AgentTaggedFileAttachment]
    package let workflowID: String?
    package let workflowName: String?

    package init(text: String, tags: [AgentTaggedFileAttachment], workflow: AgentWorkflowDefinition?) {
        self.text = text
        self.tags = tags
        workflowID = workflow?.id
        workflowName = workflow?.displayName
    }

    /// One editor can select one workflow. Keep any others visible for manual
    /// review without persisting or expanding their private templates.
    package func reviewText(selecting selectedID: String?) -> String {
        guard let workflowID, workflowID != selectedID else { return text }
        let label = "Workflow “\(workflowName ?? workflowID)”"
        return text.isEmpty ? label : label + "\n" + text
    }

    package init?(_ instruction: AgentRunPendingInstruction) {
        guard let turn = instruction.queuedTurn, let raw = instruction.localDraftText else { return nil }
        self.init(text: raw, tags: turn.tags, workflow: turn.workflow)
    }
}

/// Only explicit local queue entries are editable. Ordinary follow-ups already own a transcript row.
package struct AgentQueuedComposerTurn: Equatable {
    package let id: UUID
    package let displayText: String
    package let tags: [AgentTaggedFileAttachment]
    package let workflow: AgentWorkflowDefinition?
    package let workflowGeneration: UInt64

    @MainActor
    package func restorationText(for session: AgentTabSession, draft: String) -> String {
        let canRestore = session.selectedWorkflow == nil && session.userWorkflowSelectionMutationGeneration == workflowGeneration
        return AgentQueuedDraft(text: draft, tags: tags, workflow: workflow).reviewText(selecting: canRestore ? workflow?.id : nil)
    }

    package init(displayText: String, tags: [AgentTaggedFileAttachment], workflow: AgentWorkflowDefinition?, workflowGeneration: UInt64) {
        id = UUID()
        self.displayText = displayText
        self.tags = tags
        self.workflow = workflow
        self.workflowGeneration = workflowGeneration
    }
}

/// A provider follow-up and its separately typed, locally restorable draft. Provider text
/// may mix local and managed ACP steering; its contents never establish draft authorship.
package struct AgentRunPendingInstruction: Equatable, ExpressibleByStringLiteral {
    package let queuedTurn: AgentQueuedComposerTurn?
    package let providerText: String
    package let localDraftText: String?
    /// Retains the producer's original Stop generation across terminal follow-up handoffs.
    package let stopFence: AgentRunStartStopFence?
    package var skipsSlashExpansion: Bool

    package init(providerText: String, localDraftText: String?, stopFence: AgentRunStartStopFence? = nil, skipsSlashExpansion: Bool = false, queuedTurn: AgentQueuedComposerTurn? = nil) {
        self.queuedTurn = queuedTurn
        self.providerText = providerText
        self.localDraftText = localDraftText
        self.stopFence = stopFence
        self.skipsSlashExpansion = skipsSlashExpansion
    }

    package var followUpOptions: AgentDirectRunStartOptions {
        .init(
            skipsSlashExpansion: skipsSlashExpansion, stopFence: stopFence,
            initialUserItemID: queuedTurn?.id, restorationDraftText: queuedTurn == nil ? nil : localDraftText,
            requiresCompleteTaggedFiles: queuedTurn?.tags.isEmpty == false
        )
    }

    package func retainingStopFence(_ fence: AgentRunStartStopFence) -> Self {
        Self(providerText: providerText, localDraftText: localDraftText, stopFence: fence, skipsSlashExpansion: skipsSlashExpansion, queuedTurn: queuedTurn)
    }

    package init(stringLiteral value: String) {
        self.init(providerText: value, localDraftText: value)
    }

    package static func providerOnly(_ text: String) -> Self {
        Self(providerText: text, localDraftText: nil)
    }
}
