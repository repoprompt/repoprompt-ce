import Foundation
import RepoPromptDomainRuntime

/// User work belongs to the runtime, not the lifetime of its composer. The existing
/// fragment ledger remains the one acknowledgement authority; presentation only observes.
@MainActor
package final class AgentSessionDraftRuntime {
    private weak var scope: AgentSessionRuntimeStore.Scope?
    package var pendingTabDrafts: [UUID: String] = [:]
    package var ledger = AgentComposerDraftRestorationLedger()

    package init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    package func canEditQueue(for session: AgentTabSession) -> Bool {
        guard let scope, !scope.isRetiring, !scope.hasReleasedWriterClaims else { return false }
        return !session.isComposerSubmissionInFlight && !session.terminalCommitInProgress
            && !session.mcpFollowUpRunPending && !session.isPreparingInitialWorktree
            && !session.isChangingExecutionLocation && !session.bindingTransitionInProgress
            && !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity)
            && session.operationAdmissionFailureMessage == nil && session.pendingHandoff.providerSwitchDelivery == nil
    }

    @discardableResult
    package func enqueueComposerTurn(
        tabID: UUID,
        session: AgentTabSession,
        providerText: String,
        rawDraft: String,
        trimmedText: String,
        files: [AgentFileAttachment],
        taggedFiles: [AgentTaggedFileAttachment],
        workflow: AgentWorkflowDefinition?,
        workflowGeneration: UInt64
    ) -> Bool {
        let turn = AgentQueuedComposerTurn(
            displayText: trimmedText, attachments: files, tags: taggedFiles, workflow: workflow, workflowGeneration: workflowGeneration
        )
        session.pendingInstructions.append(.init(
            providerText: providerText, localDraftText: rawDraft, stopFence: AgentRunStartStopFence(session: session),
            skipsSlashExpansion: workflow != nil, queuedTurn: turn
        ))
        session.composerState.recoveredQueue.removeAll()
        session.noteAcceptedTaskInput()
        let fileIDs = Set(files.map(\.id))
        let tagIDs = Set(taggedFiles.map(\.id))
        session.pendingFileAttachments.removeAll { fileIDs.contains($0.id) }
        session.pendingTaggedFileAttachments.removeAll { tagIDs.contains($0.id) }
        let clearedWorkflow = session.userWorkflowSelectionMutationGeneration == workflowGeneration
        if clearedWorkflow {
            session.selectedWorkflow = nil
        }
        if scope?.sessions[tabID] === session, session.draftText.utf8.elementsEqual(rawDraft.utf8) {
            store(tabID: tabID, text: "")
        }
        return clearedWorkflow
    }

    @discardableResult
    package func cancelQueuedTurn(tabID: UUID, id: UUID, session: AgentTabSession) -> Bool {
        guard let index = session.pendingInstructions.firstIndex(where: { $0.queuedTurn?.id == id }),
              session.pendingInstructions[index].stopFence?.binding == session.persistentSessionBindingIdentity,
              let turn = session.pendingInstructions[index].queuedTurn else { return false }
        let instruction = session.pendingInstructions.remove(at: index)
        restoreRejectedSubmission(
            session: session, draftText: turn.restorationText(for: session, draft: instruction.localDraftText ?? ""),
            attachments: turn.attachments, taggedFiles: turn.tags,
            workflow: turn.workflow, workflowMutationGeneration: turn.workflowGeneration,
            message: "Returned queued message to the composer"
        )
        if !turn.attachments.isEmpty || !turn.tags.isEmpty, scope?.sessions[tabID] === session,
           instruction.stopFence?.binding == session.persistentSessionBindingIdentity
        {
            Self.preserveQueuedEditor(session)
        }
        return true
    }

    package static func restoreQueuedFiles(
        session: AgentTabSession,
        attachments: [AgentFileAttachment],
        tags: [AgentTaggedFileAttachment],
        hooks: AgentRunCoreHooks
    ) {
        if restoreAttachments(session: session, attachments: attachments, taggedFiles: tags) {
            session.isDirty = true
            hooks.presentation.requestUIRefresh(session, true)
            hooks.persistence.scheduleSave(session)
        }
    }

    package static func preserveRestoredFileQueue(_ session: AgentTabSession, hooks: AgentRunCoreHooks) {
        guard session.pendingInstructions.contains(where: {
            ($0.queuedTurn?.attachments.isEmpty == false || $0.queuedTurn?.tags.isEmpty == false)
                && $0.stopFence?.binding == session.persistentSessionBindingIdentity
        }) else { return }
        preserveQueuedEditor(session)
        hooks.persistence.scheduleSave(session)
        hooks.presentation.requestUIRefresh(session, true)
    }

    /// A dequeued turn can be refused after the scope has fenced new starts. Put it
    /// ahead of its still-queued siblings and leave the retiring editor untouched.
    @discardableResult
    package func recoverRetiringTurn(_ instruction: AgentRunPendingInstruction, for session: AgentTabSession) -> Bool {
        guard let scope, scope.isRetiring, scope.membership(of: session)?.isCurrent == true,
              let fence = instruction.stopFence, fence.binding == session.persistentSessionBindingIdentity,
              let draft = AgentQueuedDraft(instruction) else { return false }
        session.composerState.recoveredQueue.insert(draft, at: 0)
        session.isDirty = true
        return true
    }

    /// Save the merged editor only when it contains input returned from the queue.
    package static func preserveQueuedEditor(_ session: AgentTabSession) {
        session.composerState.recoveredQueue = [
            .init(
                text: session.draftText,
                attachments: session.pendingFileAttachments,
                tags: session.pendingTaggedFileAttachments,
                workflow: session.selectedWorkflow
            )
        ]
        session.isDirty = true
    }

    /// A rejected start has no subsequent terminal event to drain its siblings.
    @discardableResult
    package func recoverFileQueue(_ session: AgentTabSession, head: AgentRunPendingInstruction? = nil, message: String) -> Bool {
        guard let scope, !scope.isRetiring, let membership = scope.membership(of: session) else { return false }
        let binding = session.persistentSessionBindingIdentity
        // A delayed failure may recover its own input after Stop, never a new queue.
        let pending = session.pendingInstructions.filter {
            $0.queuedTurn != nil && $0.stopFence?.binding == binding && (head == nil || $0.stopFence == head?.stopFence)
        }
        let entries = (head.map { [$0] } ?? []) + pending
        let turns = entries.compactMap(\.queuedTurn)
        guard turns.contains(where: { !$0.attachments.isEmpty || !$0.tags.isEmpty }) else { return false }
        let ids = Set(pending.compactMap { $0.queuedTurn?.id })
        session.pendingInstructions.removeAll { $0.queuedTurn.map { ids.contains($0.id) } == true }
        let single = turns.count == 1 ? turns.first : nil
        let text = entries.compactMap { instruction -> String? in
            guard let draft = AgentQueuedDraft(instruction) else { return nil }
            return single?.restorationText(for: session, draft: draft.text) ?? draft.reviewText(selecting: nil)
        }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
        restoreRejectedSubmission(
            session: session, draftText: text, attachments: turns.flatMap(\.attachments), taggedFiles: turns.flatMap(\.tags),
            workflow: single?.workflow, workflowMutationGeneration: single?.workflowGeneration, message: message
        )
        if membership.isCurrent, session.persistentSessionBindingIdentity == binding {
            Self.preserveQueuedEditor(session)
            scope.persistence.scheduleSave(for: session)
            scope.presentation.requestUIRefresh(for: session, urgent: true)
        }
        return true
    }

    package func makeRunHooks() -> AgentQueuedWorkRecoveryHooks {
        .init(
            restoreDraftText: { [self] session, text, message, strategy in
                guard let scope, !scope.hasReleasedWriterClaims else { return }
                // Compose-tab removal detaches the live object before joining cancellation.
                // Preserve its unsent work in the existing per-tab pending storage, but never
                // redirect that recovery into a different live object reusing the tab ID.
                if let current = scope.sessions[session.tabID], current !== session { return }
                _ = restore(tabID: session.tabID, text: text, message: message, strategy: strategy)
            },
            isCurrentSessionBinding: { [self] session, fence in
                scope?.sessions[session.tabID] === session
                    && session.persistentSessionBindingIdentity == fence.binding
            },
            restoreRouteRefusedUnsentTurn: { [self] session, userItemID, message in
                _ = restoreRouteRefusedUnsentTurn(session: session, userItemID: userItemID, message: message)
            }
        )
    }

    /// Registration cancellation can leave the host live. Merge waiting inputs into its editor
    /// before a late delivery receipt can recover the head over them. Retirement already parked
    /// its queue and removed its instructions. Never replay provider-only inputs.
    package static func recoverOnShutdown(_ session: AgentTabSession, hooks: AgentQueuedWorkRecoveryHooks) {
        let binding = session.persistentSessionBindingIdentity
        guard session.pendingInstructions.contains(where: { $0.queuedTurn != nil && $0.stopFence?.binding == binding }) else { return }
        let recovery = AgentSessionPayloadBuilder.queuedDrafts(session, includingDispatches: false) ?? []
        let drafts = restoreLocalFollowUpInputs(session, queuedOnly: true)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !drafts.isEmpty {
            hooks.restoreDraftText(session, drafts.joined(separator: "\n"), "Restored queued messages after shutdown", .prependAlways)
        }
        if session.persistentSessionBindingIdentity == binding { session.composerState.recoveredQueue = recovery }
    }

    /// Keep the user's own files and workflow associated with the undelivered
    /// instruction. A reused tab cannot inherit another binding's draft.
    package static func restoreLocalFollowUpInputs(_ session: AgentTabSession, queuedOnly: Bool = false) -> [String] {
        let pending = session.pendingInstructions.filter {
            (!queuedOnly || $0.queuedTurn != nil) && ($0.stopFence == nil || $0.stopFence?.binding == session.persistentSessionBindingIdentity)
        }
        let turns = pending.compactMap(\.queuedTurn)
        let files = pending.flatMap { $0.queuedTurn?.attachments ?? $0.localACPSegments.flatMap(\.attachments) }
        let tagged = pending.flatMap { instruction in
            instruction.queuedTurn?.tags ?? instruction.localACPSegments.flatMap(\.taggedFileAttachments)
        }
        if restoreAttachments(
            session: session, attachments: files, taggedFiles: tagged
        ) || !turns.isEmpty {
            session.isDirty = true
        }
        let local = pending.filter { $0.restorableDraftText != nil }
        if local.count == 1, let turn = turns.first,
           session.selectedWorkflow == nil, session.userWorkflowSelectionMutationGeneration == turn.workflowGeneration
        {
            session.selectedWorkflow = turn.workflow
            return local.compactMap(\.restorableDraftText)
        }
        return local.compactMap { instruction in
            AgentQueuedDraft(instruction)?.reviewText(selecting: nil) ?? instruction.restorableDraftText
        }
    }

    /// Prepend undelivered files in submission order without replacing newer chips.
    package static func restoreAttachments(
        session: AgentTabSession, attachments: [AgentFileAttachment], taggedFiles: [AgentTaggedFileAttachment]
    ) -> Bool {
        guard !attachments.isEmpty || !taggedFiles.isEmpty else { return false }
        var changed = false
        var existingImages = Set(session.pendingFileAttachments.map(\.id))
        let restoredImages = attachments.filter { existingImages.insert($0.id).inserted }
        if !restoredImages.isEmpty {
            session.pendingFileAttachments = restoredImages + session.pendingFileAttachments
            changed = true
        }
        var existingPaths = Set(session.pendingTaggedFileAttachments.map(\.relativePath))
        let restoredFiles = taggedFiles.filter { existingPaths.insert($0.relativePath).inserted }
        if !restoredFiles.isEmpty {
            session.pendingTaggedFileAttachments = restoredFiles + session.pendingTaggedFileAttachments
            changed = true
        }
        return changed
    }

    /// Recovery belongs to the original runtime, even with no attached composer. A recycled tab
    /// object must never receive the rejected input's draft, attachments, or workflow.
    @discardableResult
    package func restoreRejectedSubmission(
        session: AgentTabSession, draftText: String,
        attachments: [AgentFileAttachment], taggedFiles: [AgentTaggedFileAttachment],
        workflow: AgentWorkflowDefinition?, workflowMutationGeneration: UInt64?, message: String
    ) -> Bool {
        guard let scope, let membership = scope.membership(of: session) else { return false }
        let originalWorkflowGeneration = session.userWorkflowSelectionMutationGeneration
        var changed = Self.restoreAttachments(session: session, attachments: attachments, taggedFiles: taggedFiles)
        if let workflow, let workflowMutationGeneration,
           session.userWorkflowSelectionMutationGeneration == workflowMutationGeneration,
           session.selectedWorkflow == nil
        {
            session.selectedWorkflow = workflow
            changed = true
        }
        if changed {
            session.isDirty = true
            scope.presentation.bindingChanged(session)
            scope.persistence.scheduleSave(for: session)
        }
        guard scope.membership(of: session)?.identity == membership.identity else { return false }
        let existingDraft = text(for: session.tabID)
        let composed = AgentComposerDraftRestorationReducer.compose(restoredText: draftText, above: existingDraft)
        let restoredGeneration = session.draftMutationGeneration &+ (composed == existingDraft ? 0 : 1)
        restore(
            tabID: session.tabID,
            text: composed,
            message: message,
            strategy: .replaceAlways,
            operation: .init(
                rejectedDraftText: draftText,
                draftTextBeforeRestoration: existingDraft,
                composedDraftText: composed,
                fragments: []
            )
        )
        return scope.membership(of: session)?.identity == membership.identity
            && session.draftMutationGeneration == restoredGeneration && session.draftText == composed
            && session.userWorkflowSelectionMutationGeneration == originalWorkflowGeneration
    }

    package func text(for tabID: UUID) -> String {
        scope?.sessions[tabID]?.draftText ?? pendingTabDrafts[tabID] ?? ""
    }

    package func write(tabID: UUID, text: String) {
        if let scope, let session = scope.sessions[tabID] {
            let previous = session.draftText
            if previous != text {
                let editingRecovery = !session.composerState.recoveredQueue.isEmpty
                session.draftText = text
                if editingRecovery {
                    session.isDirty = true
                    scope.persistence.scheduleSave(for: session)
                }
            }
            scope.presentation.draftChanged(session, previousText: previous)
        } else if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pendingTabDrafts.removeValue(forKey: tabID)
        } else {
            pendingTabDrafts[tabID] = text
        }
    }

    @discardableResult
    package func restore(
        tabID: UUID,
        text: String,
        message: String,
        strategy: AgentDraftRestorationStrategy,
        operation: AgentComposerDraftRestorationOperation? = nil
    ) -> AgentComposerDraftRestorationEvent {
        let receivingSession = scope?.sessions[tabID]
        let restoredText: String
        let restoredStrategy: AgentDraftRestorationStrategy
        let baseOperation: AgentComposerDraftRestorationOperation?
        if case .prependAlways = strategy, operation == nil {
            let existingDraft = self.text(for: tabID)
            restoredText = AgentComposerDraftRestorationReducer.compose(restoredText: text, above: existingDraft)
            restoredStrategy = .replaceAlways
            baseOperation = .init(
                rejectedDraftText: text, draftTextBeforeRestoration: existingDraft,
                composedDraftText: restoredText, fragments: []
            )
        } else {
            restoredText = text
            restoredStrategy = strategy
            baseOperation = operation
        }
        let restoredOperation = baseOperation.map { operation in
            AgentComposerDraftRestorationOperation(
                rejectedDraftText: operation.rejectedDraftText,
                draftTextBeforeRestoration: operation.draftTextBeforeRestoration,
                composedDraftText: operation.composedDraftText,
                fragments: operation.rejectedDraftText.isEmpty ? [] : ledger.append(tabID: tabID, text: operation.rejectedDraftText)
            )
        }
        write(tabID: tabID, text: restoredText)
        let event = AgentComposerDraftRestorationEvent(
            id: UUID(), tabID: tabID, text: restoredText, message: message,
            strategy: restoredStrategy, operation: restoredOperation
        )
        // A synchronous presentation observer may replace the tab while handling draftChanged.
        // Never deliver this originating restoration event to that replacement.
        if let scope, let receivingSession, scope.sessions[tabID] === receivingSession {
            scope.presentation.draftRestored(receivingSession, event: event)
        }
        return event
    }

    package func store(tabID: UUID, text: String, acknowledgingThrough sequence: UInt64 = 0) {
        ledger.acknowledge(tabID: tabID, through: sequence)
        let pending = ledger.tabs[tabID]?.pendingFragments ?? []
        let storedText = pending.reduce(text) { result, fragment in
            AgentComposerDraftRestorationReducer.compose(restoredText: fragment.text, above: result)
        }
        ledger.markStoredDraft(tabID: tabID, through: pending.last?.sequence ?? sequence)
        write(tabID: tabID, text: storedText)
    }

    package func loadSnapshot(tabID: UUID) -> AgentComposerDraftSnapshot {
        let snapshot = AgentComposerDraftSnapshot(
            text: text(for: tabID), restorationSequence: ledger.tabs[tabID]?.storedDraftSequence ?? 0
        )
        ledger.acknowledge(tabID: tabID, through: snapshot.restorationSequence)
        return snapshot
    }

    /// A recycled tab ID cannot redirect the originating runner's refusal into a successor.
    @discardableResult
    package func restoreRouteRefusedUnsentTurn(session: AgentTabSession, userItemID: UUID, message: String) -> Bool {
        guard let scope, scope.sessions[session.tabID] === session,
              let index = session.items.firstIndex(where: { $0.id == userItemID })
        else { return false }
        let item = session.items[index]
        guard item.kind == .user,
              session.items[(index + 1)...].allSatisfy({ $0.kind == .error }),
              !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              item.attachments.isEmpty, item.taggedFileAttachments.isEmpty,
              item.workflow == nil, !item.hasNonLocalProvenance,
              session.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        guard session.removeItem(at: index) != nil else { return false }
        session.pendingTurnRuntimeAnchors.removeAll { $0.userItemID == userItemID }
        session.isDirty = true
        restore(tabID: session.tabID, text: item.text, message: message, strategy: .prependAlways)
        scope.presentation.requestUIRefresh(for: session, urgent: true)
        scope.persistence.scheduleSave(for: session)
        return true
    }
}

package struct AgentComposerDraftRestorationEvent: Equatable, Identifiable {
    package let id: UUID
    package let tabID: UUID
    package let text: String
    package let message: String
    package let strategy: AgentDraftRestorationStrategy
    package let operation: AgentComposerDraftRestorationOperation?

    package init(
        id: UUID,
        tabID: UUID,
        text: String,
        message: String,
        strategy: AgentDraftRestorationStrategy,
        operation: AgentComposerDraftRestorationOperation? = nil
    ) {
        self.id = id
        self.tabID = tabID
        self.text = text
        self.message = message
        self.strategy = strategy
        self.operation = operation
    }
}
