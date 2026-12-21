import Foundation
import RepoPromptDomainRuntime

/// Owned composer draft, workflow, and pending-attachment state for an `AgentTabSession`.
/// Kept explicitly separate from authoritative run/persistence/oversight state, and intentionally
/// NOT `@Published` as a whole so `draftText` keystrokes do not emit `session.objectWillChange`.
package struct AgentTabSessionComposerState {
    var hasDraft: Bool {
        !draftText.isEmpty || !pendingFileAttachments.isEmpty || !pendingTaggedFileAttachments.isEmpty || !recoveredQueue.isEmpty
    }

    package var recoveredQueue: [AgentQueuedDraft] = []
    private var isRetiring = false

    /// A closing editor can still receive teardown callbacks. Keep its final save independent
    /// of later changes to ordinary draft text, tags and workflow selection.
    mutating func retire(with drafts: [AgentQueuedDraft]) {
        isRetiring = true
        recoveredQueue = drafts
    }

    package var draftText: String = "" {
        didSet {
            guard draftText != oldValue else { return }
            updateRecoveredDraft()
            draftMutationGeneration &+= 1
        }
    }

    package private(set) var draftMutationGeneration: UInt64 = 0

    /// Selected workflow template for next message.
    package var selectedWorkflow: AgentWorkflowDefinition? {
        didSet {
            if selectedWorkflow?.id != oldValue?.id { updateRecoveredDraft() }
        }
    }

    package var userWorkflowSelectionMutationGeneration: UInt64 = 0

    /// Pending image and tagged-file attachments for the next user turn.
    package var pendingFileAttachments: [AgentFileAttachment] = [] {
        didSet {
            if pendingFileAttachments != oldValue { updateRecoveredDraft() }
        }
    }

    package var attachmentNotice: (id: UUID, message: String, generation: UInt64)?
    package var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] = [] {
        didSet {
            if pendingTaggedFileAttachments != oldValue { updateRecoveredDraft() }
        }
    }

    /// Editing a recovered draft replaces its original snapshots. A plain draft
    /// that was never queued does not opt in to transcript persistence.
    private mutating func updateRecoveredDraft() {
        guard !isRetiring, !recoveredQueue.isEmpty else { return }
        if draftText.isEmpty, pendingFileAttachments.isEmpty, pendingTaggedFileAttachments.isEmpty, selectedWorkflow == nil {
            recoveredQueue.removeAll()
        } else {
            recoveredQueue = [.init(text: draftText, attachments: pendingFileAttachments, tags: pendingTaggedFileAttachments, workflow: selectedWorkflow)]
        }
    }

    /// Keep editable drafts in the save snapshot until the corresponding row takes ownership.
    /// Sweep protection continues until the provider reserves its files.
    struct DispatchingTurn {
        let id: UUID
        let instruction: AgentRunPendingInstruction
        var published = false
    }

    private(set) var dispatchingTurns: [DispatchingTurn] = []
    package var hasDispatchingTurns: Bool {
        !dispatchingTurns.isEmpty
    }

    mutating func beginDispatch(_ instruction: AgentRunPendingInstruction) {
        guard let id = instruction.queuedTurn?.id, !dispatchingTurns.contains(where: { $0.id == id }) else { return }
        dispatchingTurns.append(.init(id: id, instruction: instruction))
    }

    mutating func publishDispatch(_ id: UUID) {
        guard let index = dispatchingTurns.firstIndex(where: { $0.id == id }) else { return }
        dispatchingTurns[index].published = true
    }

    mutating func finishDispatch(_ id: UUID) {
        dispatchingTurns.removeAll { $0.id == id }
    }

    package var attachmentsPendingProviderConsumptionCleanup: [AgentFileAttachment] = []
    package var attachmentTurnState: AgentAttachmentTurnState = .idle
    /// `AgentSessions/attachments` of the workspace this turn was sent from, captured when its
    /// images are reserved so a mid-turn workspace switch cannot retain them elsewhere.
    package var attachmentRetentionPlacement: AgentSessionAttachmentPlacement?

    /// Ephemeral location intent for a new manual thread. Consumed on first send and never persisted.
    package var pendingInitialStartLocation: AgentInitialStartLocation = .local
    package var composerSubmissionToken = UUID()
}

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
            trackAttachmentStateAccess()
            guard let notice = composerState.attachmentNotice, notice.generation == bindingTransitionGeneration else { return nil }
            return (notice.id, notice.message)
        }
        set {
            composerState.attachmentNotice = newValue.map { ($0.id, $0.message, bindingTransitionGeneration) }
            notifyAttachmentStateChanged()
        }
    }

    /// Pending image attachments for the next user turn.
    var pendingFileAttachments: [AgentFileAttachment] {
        get {
            trackAttachmentStateAccess()
            return composerState.pendingFileAttachments
        }
        set {
            composerState.pendingFileAttachments = newValue
            notifyAttachmentStateChanged()
        }
    }

    /// Pending tagged-file attachments for the next user turn.
    var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] {
        get {
            trackAttachmentStateAccess()
            return composerState.pendingTaggedFileAttachments
        }
        set {
            composerState.pendingTaggedFileAttachments = newValue
            notifyAttachmentStateChanged()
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
