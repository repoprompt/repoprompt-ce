import Foundation
import RepoPromptDomainRuntime

/// Restart recovery contains only local input, never expanded provider instructions.
package struct AgentQueuedDraft: Codable, Equatable {
    package let text: String
    package private(set) var attachments: [AgentFileAttachment]
    package let tags: [AgentTaggedFileAttachment]
    package let workflowID: String?
    package let workflowName: String?

    package init(text: String, attachments: [AgentFileAttachment] = [], tags: [AgentTaggedFileAttachment], workflow: AgentWorkflowDefinition?) {
        self.text = text
        self.attachments = attachments
        self.tags = tags
        workflowID = workflow?.id
        workflowName = workflow?.displayName
    }

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        text = try values.decode(String.self, forKey: .text)
        attachments = try values.decodeIfPresent([AgentFileAttachment].self, forKey: .attachments) ?? []
        tags = try values.decode([AgentTaggedFileAttachment].self, forKey: .tags)
        workflowID = try values.decodeIfPresent(String.self, forKey: .workflowID)
        workflowName = try values.decodeIfPresent(String.self, forKey: .workflowName)
    }

    /// Persisted paths cannot grant access to files outside the intake directory.
    package static func unavailableFiles(_ files: [AgentFileAttachment]) -> Set<UUID> {
        guard !files.isEmpty else { return [] }
        let root = AgentAttachmentStore.managedStorageRootURL(for: FileManager.default.temporaryDirectory).resolvingSymlinksInPath()
        let store = AgentAttachmentStore()
        return Set(files.compactMap { file -> UUID? in
            guard case let .localFile(path) = file.source else { return nil }
            let url = URL(fileURLWithPath: path)
            guard url.resolvingSymlinksInPath().deletingLastPathComponent().path == root.path,
                  (try? store.admit(sourceURL: url)) != nil else { return file.id }
            return nil
        })
    }

    package mutating func removeUnavailableFiles(_ ids: Set<UUID>) {
        attachments.removeAll { ids.contains($0.id) }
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
        self.init(text: raw, attachments: turn.attachments, tags: turn.tags, workflow: turn.workflow)
    }
}

/// Only explicit local queue entries are editable. Ordinary follow-ups already own a transcript row.
package struct AgentQueuedComposerTurn: Equatable {
    package let id: UUID
    package let displayText: String
    package let attachments: [AgentFileAttachment]
    package let tags: [AgentTaggedFileAttachment]
    package let workflow: AgentWorkflowDefinition?
    package let workflowGeneration: UInt64

    @MainActor
    package func restorationText(for session: AgentTabSession, draft: String) -> String {
        let canRestore = session.selectedWorkflow == nil && session.userWorkflowSelectionMutationGeneration == workflowGeneration
        return AgentQueuedDraft(text: draft, tags: tags, workflow: workflow).reviewText(selecting: canRestore ? workflow?.id : nil)
    }

    package init(displayText: String, attachments: [AgentFileAttachment] = [], tags: [AgentTaggedFileAttachment], workflow: AgentWorkflowDefinition?, workflowGeneration: UInt64) {
        id = UUID()
        self.displayText = displayText
        self.attachments = attachments
        self.tags = tags
        self.workflow = workflow
        self.workflowGeneration = workflowGeneration
    }
}

/// A provider follow-up and its separately typed, locally restorable draft. Provider text
/// may mix local and managed ACP steering; its contents never establish draft authorship.
package struct AgentRunPendingInstruction: Equatable, ExpressibleByStringLiteral {
    /// Keep each producer's authority separate so revocation can remove only its segment.
    package struct ACPManagedFollowUpContext {
        package let segments: [AgentTabSession.ACPSteeringInstruction]
        package init(segments: [AgentTabSession.ACPSteeringInstruction]) {
            self.segments = segments
        }
    }

    package let acpManagedContext: ACPManagedFollowUpContext?
    package let queuedTurn: AgentQueuedComposerTurn?
    package let providerText: String
    package let localDraftText: String?
    /// Retains the producer's original Stop generation across terminal follow-up handoffs.
    package let stopFence: AgentRunStartStopFence?
    package var skipsSlashExpansion: Bool

    package init(
        providerText: String, localDraftText: String?, stopFence: AgentRunStartStopFence? = nil,
        skipsSlashExpansion: Bool = false, queuedTurn: AgentQueuedComposerTurn? = nil,
        acpManagedContext: ACPManagedFollowUpContext? = nil
    ) {
        self.queuedTurn = queuedTurn
        self.acpManagedContext = acpManagedContext
        self.providerText = providerText
        self.localDraftText = localDraftText
        self.stopFence = stopFence
        self.skipsSlashExpansion = skipsSlashExpansion
    }

    /// Typed rollovers and queued composer turns require their own admission and recovery.
    package var canDeliverThroughInstructionWait: Bool {
        queuedTurn == nil && acpManagedContext == nil
    }

    package var followUpAttachments: [AgentFileAttachment] {
        queuedTurn?.attachments ?? acpManagedContext?.segments.flatMap(\.attachments) ?? []
    }

    package var followUpTags: [AgentTaggedFileAttachment] {
        if let queuedTurn { return queuedTurn.tags }
        return acpManagedContext?.segments.flatMap { $0.providerTaggedFileAttachments ?? $0.taggedFileAttachments } ?? []
    }

    package var followUpOptions: AgentDirectRunStartOptions {
        .init(
            skipsSlashExpansion: skipsSlashExpansion, stopFence: stopFence,
            initialUserItemID: queuedTurn?.id, restorationDraftText: queuedTurn == nil ? nil : localDraftText,
            requiresCompleteTaggedFiles: !followUpTags.isEmpty
        )
    }

    package func retainingStopFence(_ fence: AgentRunStartStopFence) -> Self {
        Self(
            providerText: providerText, localDraftText: localDraftText, stopFence: fence, skipsSlashExpansion: skipsSlashExpansion,
            queuedTurn: queuedTurn, acpManagedContext: acpManagedContext
        )
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.providerText == rhs.providerText && lhs.localDraftText == rhs.localDraftText
            && lhs.stopFence == rhs.stopFence && lhs.skipsSlashExpansion == rhs.skipsSlashExpansion
            && lhs.queuedTurn == rhs.queuedTurn
            && lhs.acpManagedContext?.segments.map(\.id) == rhs.acpManagedContext?.segments.map(\.id)
    }

    package init(stringLiteral value: String) {
        self.init(providerText: value, localDraftText: value)
    }

    package static func providerOnly(_ text: String) -> Self {
        Self(providerText: text, localDraftText: nil)
    }
}

@MainActor
package extension AgentRunPendingInstruction {
    var localACPSegments: [AgentTabSession.ACPSteeringInstruction] {
        acpManagedContext?.segments.filter { $0.managed == nil && $0.runtimeInputAdmission?.ownsCleanup() != false } ?? []
    }

    var restorableDraftText: String? {
        guard acpManagedContext != nil else { return localDraftText }
        let drafts = localACPSegments.map(\.draftText).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return drafts.isEmpty ? nil : drafts.joined(separator: "\n")
    }
}
