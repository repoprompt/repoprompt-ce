import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Owned composer draft, workflow, and pending-attachment state for an `AgentTabSession`.
/// Kept explicitly separate from authoritative run/persistence/oversight state, and intentionally
/// NOT `@Published` as a whole so `draftText` keystrokes do not emit `session.objectWillChange`.
@MainActor
struct AgentTabSessionComposerState {
    var draftText: String = "" {
        didSet {
            guard draftText != oldValue else { return }
            draftMutationGeneration &+= 1
        }
    }

    private(set) var draftMutationGeneration: UInt64 = 0

    /// Selected workflow template for next message.
    var selectedWorkflow: AgentWorkflowDefinition?
    var userWorkflowSelectionMutationGeneration: UInt64 = 0

    /// Pending image and tagged-file attachments for the next user turn.
    var pendingFileAttachments: [AgentFileAttachment] = []
    var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] = []
    var attachmentsPendingProviderConsumptionCleanup: [AgentFileAttachment] = []
    var attachmentTurnState: AgentModeViewModel.AttachmentTurnState = .idle
    /// `AgentSessions/attachments` of the workspace this turn was sent from, captured when its
    /// images are reserved so a mid-turn workspace switch cannot retain them elsewhere.
    var attachmentRetentionPlacement: AgentSessionAttachmentPlacement?

    /// Ephemeral location intent for a new manual thread. Consumed on first send and never persisted.
    var pendingInitialStartLocation: AgentModeViewModel.InitialStartLocation = .local
    var composerSubmissionToken = UUID()
}

@MainActor
extension AgentTabSession {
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

    var attachmentTurnState: AgentModeViewModel.AttachmentTurnState {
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

    var pendingInitialStartLocation: AgentModeViewModel.InitialStartLocation {
        get { composerState.pendingInitialStartLocation }
        set { composerState.pendingInitialStartLocation = newValue }
    }

    var composerSubmissionToken: UUID {
        get { composerState.composerSubmissionToken }
        set { composerState.composerSubmissionToken = newValue }
    }
}
