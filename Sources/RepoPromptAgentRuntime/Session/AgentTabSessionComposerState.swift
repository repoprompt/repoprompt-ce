import Foundation
import RepoPromptDomainRuntime

/// Owned composer draft, workflow, and pending-attachment state for an `AgentTabSession`.
/// Kept explicitly separate from authoritative run/persistence/oversight state, and intentionally
/// NOT `@Published` as a whole so `draftText` keystrokes do not emit `session.objectWillChange`.
@MainActor
package struct AgentTabSessionComposerState {
    var hasDraft: Bool {
        !draftText.isEmpty || !pendingFileAttachments.isEmpty || !pendingTaggedFileAttachments.isEmpty
    }

    package var draftText: String = "" {
        didSet {
            guard draftText != oldValue else { return }
            draftMutationGeneration &+= 1
        }
    }

    package private(set) var draftMutationGeneration: UInt64 = 0

    /// Selected workflow template for next message.
    package var selectedWorkflow: AgentWorkflowDefinition?
    package var userWorkflowSelectionMutationGeneration: UInt64 = 0

    /// Pending image and tagged-file attachments for the next user turn.
    package var pendingFileAttachments: [AgentFileAttachment] = []
    package var attachmentNotice: (id: UUID, message: String, generation: UInt64)?
    package var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] = []
    package var attachmentsPendingProviderConsumptionCleanup: [AgentFileAttachment] = []
    package var attachmentTurnState: AgentAttachmentTurnState = .idle
    /// `AgentSessions/attachments` of the workspace this turn was sent from, captured when its
    /// images are reserved so a mid-turn workspace switch cannot retain them elsewhere.
    package var attachmentRetentionPlacement: AgentSessionAttachmentPlacement?

    /// Ephemeral location intent for a new manual thread. Consumed on first send and never persisted.
    package var pendingInitialStartLocation: AgentInitialStartLocation = .local
    package var composerSubmissionToken = UUID()
}

@MainActor
package extension AgentTabSession {
    /// Draft text for input field.
    var draftText: String {
        get { composerState.draftText }
        set { composerState.draftText = newValue }
    }

    var draftMutationGeneration: UInt64 {
        composerState.draftMutationGeneration
    }

    /// Selected workflow template for next message.
    var selectedWorkflow: AgentWorkflowDefinition? {
        get { composerState.selectedWorkflow }
        set { composerState.selectedWorkflow = newValue }
    }

    var userWorkflowSelectionMutationGeneration: UInt64 {
        get { composerState.userWorkflowSelectionMutationGeneration }
        set { composerState.userWorkflowSelectionMutationGeneration = newValue }
    }

    /// Transient import failures belong to the draft's binding, including when its tab is offscreen.
    var attachmentNotice: (id: UUID, message: String)? {
        get {
            guard let notice = composerState.attachmentNotice, notice.generation == bindingTransitionGeneration else { return nil }
            return (notice.id, notice.message)
        }
        set {
            objectWillChange.send()
            composerState.attachmentNotice = newValue.map { ($0.id, $0.message, bindingTransitionGeneration) }
        }
    }

    /// Pending image attachments for the next user turn.
    /// Emits `objectWillChange` before mutation to preserve `@Published` `willSet` semantics.
    var pendingFileAttachments: [AgentFileAttachment] {
        get { composerState.pendingFileAttachments }
        set {
            objectWillChange.send()
            composerState.pendingFileAttachments = newValue
        }
    }

    /// Pending tagged-file attachments for the next user turn.
    /// Emits `objectWillChange` before mutation to preserve `@Published` `willSet` semantics.
    var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] {
        get { composerState.pendingTaggedFileAttachments }
        set {
            objectWillChange.send()
            composerState.pendingTaggedFileAttachments = newValue
        }
    }

    var attachmentsPendingProviderConsumptionCleanup: [AgentFileAttachment] {
        get { composerState.attachmentsPendingProviderConsumptionCleanup }
        set { composerState.attachmentsPendingProviderConsumptionCleanup = newValue }
    }

    var attachmentTurnState: AgentAttachmentTurnState {
        get { composerState.attachmentTurnState }
        set { composerState.attachmentTurnState = newValue }
    }

    var attachmentRetentionPlacement: AgentSessionAttachmentPlacement? {
        get { composerState.attachmentRetentionPlacement }
        set { composerState.attachmentRetentionPlacement = newValue }
    }

    var attachmentRetentionRoot: URL? {
        composerState.attachmentRetentionPlacement?.location.retainedRoot
    }

    var pendingInitialStartLocation: AgentInitialStartLocation {
        get { composerState.pendingInitialStartLocation }
        set { composerState.pendingInitialStartLocation = newValue }
    }

    var composerSubmissionToken: UUID {
        get { composerState.composerSubmissionToken }
        set { composerState.composerSubmissionToken = newValue }
    }
}
