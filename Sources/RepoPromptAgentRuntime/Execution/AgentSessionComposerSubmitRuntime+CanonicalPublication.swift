import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

package extension AgentSessionComposerSubmitRuntime {
    nonisolated static let staleTargetMessage = "This composer changed before the message could be sent. Please try again."

    /// The exact command and user input admitted to this publication. The transcript revision
    /// qualifies rollback. Forward dispatch checks the submitted row and the writer directly.
    struct CanonicalPublication {
        package let attemptID: UUID
        package let command: AgentSessionRuntimeStore.Command
        package let membership: AgentSessionRuntimeStore.Membership
        package let item: AgentChatItem
        package let expectedSourceRevision: Int
        package let draftGeneration: UInt64
        package let workflowGeneration: UInt64

        package init(
            attemptID: UUID,
            command: AgentSessionRuntimeStore.Command,
            membership: AgentSessionRuntimeStore.Membership,
            item: AgentChatItem,
            expectedSourceRevision: Int,
            draftGeneration: UInt64,
            workflowGeneration: UInt64
        ) {
            self.attemptID = attemptID
            self.command = command
            self.membership = membership
            self.item = item
            self.expectedSourceRevision = expectedSourceRevision
            self.draftGeneration = draftGeneration
            self.workflowGeneration = workflowGeneration
        }
    }

    struct PublishedInput {
        package let publication: CanonicalPublication
        package let anchorRollback: AgentTurnUserAnchorRollbackState
        package let localComposerCandidate: UUID?

        package init(
            publication: CanonicalPublication,
            anchorRollback: AgentTurnUserAnchorRollbackState,
            localComposerCandidate: UUID?
        ) {
            self.publication = publication
            self.anchorRollback = anchorRollback
            self.localComposerCandidate = localComposerCandidate
        }
    }

    /// Immutable rollback evidence captured at canonical publication time.
    struct CanonicalRollbackPayload {
        package let publication: CanonicalPublication
        package let userItemID: UUID
        package let draftText: String
        package let attachments: [AgentFileAttachment]
        package let taggedFiles: [AgentTaggedFileAttachment]
        package let workflow: AgentWorkflowDefinition?
        package let workflowMutationGeneration: UInt64?
        package let anchorRollback: AgentTurnUserAnchorRollbackState
        package let localComposerCandidate: UUID?
        package let isCodexProviderSwitchHandover: Bool

        package init(
            publication: CanonicalPublication,
            userItemID: UUID,
            draftText: String,
            attachments: [AgentFileAttachment],
            taggedFiles: [AgentTaggedFileAttachment],
            workflow: AgentWorkflowDefinition?,
            workflowMutationGeneration: UInt64?,
            anchorRollback: AgentTurnUserAnchorRollbackState,
            localComposerCandidate: UUID?,
            isCodexProviderSwitchHandover: Bool
        ) {
            self.publication = publication
            self.userItemID = userItemID
            self.draftText = draftText
            self.attachments = attachments
            self.taggedFiles = taggedFiles
            self.workflow = workflow
            self.workflowMutationGeneration = workflowMutationGeneration
            self.anchorRollback = anchorRollback
            self.localComposerCandidate = localComposerCandidate
            self.isCodexProviderSwitchHandover = isCodexProviderSwitchHandover
        }
    }

    func acceptedInputIndex(for publication: CanonicalPublication) -> Int? {
        let items = publication.command.writer.session.items
        guard let index = items.firstIndex(where: { $0.id == publication.item.id }),
              items[index] == publication.item else { return nil }
        return index
    }

    func captureCanonicalPublication(
        claim: AgentSessionComposerSubmitClaim,
        hostIsCurrent: () -> Bool,
        command: AgentSessionRuntimeStore.Command,
        item: AgentChatItem
    ) -> CanonicalPublication? {
        let owner = claim.scope
        let session = command.writer.session
        guard owner.submissions === self, hostIsCurrent(),
              command.isCurrent, isCurrent(claim),
              let membership = owner.membership(of: session),
              !session.items.contains(where: { $0.id == item.id })
        else { return nil }
        return CanonicalPublication(
            attemptID: claim.receipt.attemptID,
            command: command,
            membership: membership,
            item: item,
            expectedSourceRevision: session.sourceItemsRevision &+ 1,
            draftGeneration: session.draftMutationGeneration,
            workflowGeneration: session.userWorkflowSelectionMutationGeneration
        )
    }

    /// Publish through the already admitted writer. Presentation supplies text and attachments;
    /// the originating session records its own row, anchor and local-input occurrence.
    func publishCanonicalInput(
        _ item: AgentChatItem,
        claim: AgentSessionComposerSubmitClaim,
        hostIsCurrent: () -> Bool,
        command: AgentSessionRuntimeStore.Command,
        registersLocalComposerOrigin: Bool
    ) -> PublishedInput? {
        guard let session = claim.cancellation.runTarget,
              let publication = captureCanonicalPublication(
                  claim: claim, hostIsCurrent: hostIsCurrent, command: command, item: item
              )
        else { return nil }
        let anchorRollback = claim.scope.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: item)
        session.appendItem(item)
        claim.cancellation.recordOptimisticInput(item.id, on: session)
        let localComposerCandidate: UUID? = if registersLocalComposerOrigin, publication.membership.isCurrent,
                                               let index = acceptedInputIndex(for: publication)
        {
            session.registerLocalComposerCandidate(itemID: item.id, at: index)
        } else { nil }
        return PublishedInput(
            publication: publication,
            anchorRollback: anchorRollback,
            localComposerCandidate: localComposerCandidate
        )
    }

    func permitsTransfer(
        _ publication: CanonicalPublication,
        claim: AgentSessionComposerSubmitClaim,
        hostIsCurrent: () -> Bool,
        stop: AgentRunStartStopFence
    ) -> Bool {
        let writer = publication.command.writer
        return writer.scope === claim.scope && hostIsCurrent() && isCurrent(claim)
            && writer.session.composerStartCancellation === claim.cancellation
            && publication.membership.isCurrent && publication.command.isCurrent
            && claim.receipt.attemptID == publication.attemptID
            && acceptedInputIndex(for: publication) != nil
            && stop.permitsStart(of: writer.session)
    }

    /// Refusal recovery consumes only the original publication evidence, not fresh admission.
    /// A changed transcript/composer is retained instead of guessing which successor bytes to undo.
    @discardableResult
    func rollbackCanonicalPublication(
        _ payload: CanonicalRollbackPayload,
        claim: AgentSessionComposerSubmitClaim,
        message: String,
        releasedFiles: Bool = false
    ) -> Bool {
        let owner = claim.scope
        let receipt = payload.publication
        let session = receipt.command.writer.session
        guard owner.submissions === self, receipt.command.writer.scope === owner, receipt.command.writer.ownsPersistentClaim,
              claim.receipt.attemptID == receipt.attemptID,
              owner.membership(of: session)?.identity == receipt.membership.identity,
              payload.userItemID == receipt.item.id else { return false }
        let draftIsCurrent = session.draftMutationGeneration == receipt.draftGeneration
            || (
                session === claim.sourceSession && session.draftText.isEmpty
                    && session.draftMutationGeneration == claim.cancellation.ownedDraftClearGeneration
            )
        let canRemoveRow = draftIsCurrent && session.userWorkflowSelectionMutationGeneration == receipt.workflowGeneration
            && session.sourceItemsRevision == receipt.expectedSourceRevision && session.items.contains(receipt.item)
        // Streaming may invalidate row removal after the composer released the files.
        // Restore unsent input only to its exact writer, retaining the diagnostic and newer edits.
        guard canRemoveRow || (releasedFiles && receipt.command.writer.isCurrent)
        else { return false }
        let savedHandover = payload.isCodexProviderSwitchHandover && session.pendingHandoff.providerSwitchDelivery == .sending
        let handoffRevision = session.pendingHandoffRevision
        func ownsUnsentTail() -> Bool {
            guard let proof = session.pendingHandoff.providerSwitchDispatch, proof.acceptedInputID == payload.userItemID,
                  proof.dispatchID == nil, proof.runID == nil, proof.stopFence.permitsStart(of: session),
                  session.pendingHandoffRevision == handoffRevision, receipt.command.isCurrent,
                  receipt.item.kind == .user, session.items.last == receipt.item,
                  let tail = session.transcript.turns.last, tail.retentionTier == .full,
                  tail.conclusionActivityID == nil,
                  tail.request == AgentTranscriptRequestAnchor(from: receipt.item) else { return false }
            // Import creates one empty span with the request, before any provider activity.
            guard let span = tail.responseSpans.first else { return true }
            return tail.responseSpans.count == 1 && span.activities.isEmpty && span.providerTurnID == nil
                && span.collapsedSummary == nil
        }
        guard !savedHandover || ownsUnsentTail() else { return false }
        // Preserve owed user data before row removal can synchronously notify a presenter.
        let originalDraftIsStillPresent = session.draftMutationGeneration == receipt.draftGeneration
            && session.draftText == payload.draftText
        let draft = claim.cancellation.didRestoreDraft || originalDraftIsStillPresent
            ? "" : (claim.cancellation.takeOwedDraftForRecovery() ?? payload.draftText)
        if let peer = claim.cancellation.peerInput {
            peer.restore()
        } else {
            guard owner.drafts.restoreRejectedSubmission(
                session: session, draftText: draft,
                attachments: payload.attachments, taggedFiles: payload.taggedFiles,
                workflow: payload.workflow, workflowMutationGeneration: payload.workflowMutationGeneration, message: message
            ) else { return false }
        }
        guard canRemoveRow, owner.membership(of: session)?.identity == receipt.membership.identity,
              session.sourceItemsRevision == receipt.expectedSourceRevision,
              let index = session.items.firstIndex(of: receipt.item)
        else { return false }
        owner.turnTiming.rollbackAgentTurnUserAnchor(payload.anchorRollback, session: session)
        guard owner.membership(of: session)?.identity == receipt.membership.identity,
              session.sourceItemsRevision == receipt.expectedSourceRevision,
              session.items.indices.contains(index), session.items[index] == receipt.item else { return false }
        // The sending save already captured this optimistic request. Drop its full-detail
        // seed before source removal triggers a rebuild that would restore it on reload.
        if savedHandover {
            guard ownsUnsentTail() else { return false }
            session.transcript.turns.removeLast()
        }
        guard session.removeItem(at: index) != nil else { return false }
        guard owner.membership(of: session)?.identity == receipt.membership.identity else { return true }
        owner.presentation.requestUIRefresh(for: session, urgent: true)
        if owner.membership(of: session)?.identity == receipt.membership.identity { owner.persistence.scheduleSave(for: session) }
        return true
    }

    func restoreUnsentInput(
        _ payload: CanonicalRollbackPayload,
        claim: AgentSessionComposerSubmitClaim,
        message: String,
        rejectedPresentation: ((String) -> Void)?,
        releasedFiles: Bool = false
    ) -> Bool {
        // Pending-start Stop has already recovered the input. A late receipt cannot
        // reattach files the user removed after Stop.
        if claim.cancellation.isWithdrawn { return true }
        let restored = rollbackCanonicalPublication(payload, claim: claim, message: message, releasedFiles: releasedFiles)
        let session = payload.publication.command.writer.session
        session.settleLocalComposerOrigin(payload.localComposerCandidate, disposition: restored ? .rolledBack : .retained)
        if restored {
            rejectedPresentation?(message)
        }
        return restored
    }

    func recordInputDiagnostic(
        _ publication: CanonicalPublication,
        outcome: AgentSessionMessageDelivery.DiagnosticKind,
        message: String
    ) {
        let writer = publication.command.writer
        let session = writer.session
        guard writer.ownsPersistentClaim, publication.membership.isCurrent,
              session.items.contains(where: { $0.id == publication.item.id }) else { return }
        let text = "Message \(publication.item.sequenceIndex + 1). \(message)"
        session.appendItem(.system(text, sequenceIndex: session.nextSequenceIndex, recoveryDiagnostic: .init(
            reason: "agentInput", outcome: outcome.rawValue, text: text
        )))
        session.isDirty = true
        writer.scope.presentation.requestUIRefresh(for: session, urgent: true)
        writer.scope.persistence.scheduleSave(for: session)
    }

    /// Coordinates the canonical publish -> transfer -> acceptance/recovery transaction
    /// entirely inside the runtime while keeping provider routing and launch pluggable.
    func acceptCanonicalInputCore<Payload>(
        row templateRow: AgentChatItem,
        claim: AgentSessionComposerSubmitClaim,
        stopFence: AgentRunStartStopFence?,
        registersLocalComposerOrigin: Bool,
        consumesPreparedAttachments: Bool,
        workflowMutationGeneration: UInt64?,
        hostIsCurrent: () -> Bool,
        validatePrePublish: (AgentTabSession) -> String? = { _ in nil },
        beforePublish: (AgentTabSession) -> Void = { _ in },
        makePayload: (AgentTabSession, AgentChatItem, PublishedInput, AgentRunStartStopFence) -> (payload: Payload, rollback: CanonicalRollbackPayload),
        rejectedPresentation: ((String) -> Void)? = nil,
        enqueue: (Payload, AgentTabSession, AgentSessionRuntimeStore.Command, AgentRunStartStopFence, AgentSessionMessageDelivery.Receipt) -> String?,
        didAccept: (Payload, AgentTabSession) -> Void = { _, _ in }
    ) -> AgentSessionMessageDelivery.Admission {
        let owner = claim.scope
        let stale = Self.staleTargetMessage
        guard owner.submissions === self, hostIsCurrent(),
              let session = claim.cancellation.runTarget,
              let command = dispatchCommand(for: claim, on: session),
              let stop = stopFence ?? claim.cancellation.pendingStartFence(for: session),
              stop.permitsStart(of: session) else { return .refused(stale) }
        if let failure = session.operationAdmissionFailureMessage { return .refused(failure) }
        if let prePublishFailure = validatePrePublish(session) { return .refused(prePublishFailure) }
        let provider = session.selectedAgent
        let model = session.selectedModelRaw
        // Waiting replies use a delivery receipt without registering a startup producer.
        // Record the actual transfer so a delayed refusal can restore files above newer typing.
        var releasedFiles = false
        return owner.messageDelivery.submit(
            publicationFailure: stale,
            publish: {
                beforePublish(session)
                var row = templateRow
                row.sequenceIndex = session.nextSequenceIndex
                guard let accepted = publishCanonicalInput(
                    row, claim: claim, hostIsCurrent: hostIsCurrent, command: command,
                    registersLocalComposerOrigin: registersLocalComposerOrigin
                ) else { return nil }
                return makePayload(session, row, accepted, stop)
            },
            restore: { [self] prepared, message in
                restoreUnsentInput(
                    prepared.rollback, claim: claim, message: message,
                    rejectedPresentation: rejectedPresentation, releasedFiles: releasedFiles
                )
            },
            record: { [self] prepared, kind, message in
                recordInputDiagnostic(prepared.rollback.publication, outcome: kind, message: message)
            },
            enqueue: { prepared, receipt in
                guard session.selectedAgent == provider, session.selectedModelRaw == model,
                      permitsTransfer(prepared.rollback.publication, claim: claim, hostIsCurrent: hostIsCurrent, stop: stop)
                else { return stale }
                return enqueue(prepared.payload, session, command, stop, receipt)
            },
            didEnqueue: { prepared in
                let row = prepared.rollback.publication.item
                if consumesPreparedAttachments {
                    if session.userWorkflowSelectionMutationGeneration == workflowMutationGeneration {
                        session.selectedWorkflow = nil
                    }
                    let imageIDs = Set(row.attachments.map(\.id))
                    let fileIDs = Set(row.taggedFileAttachments.map(\.id))
                    session.pendingFileAttachments.removeAll { imageIDs.contains($0.id) }
                    session.pendingTaggedFileAttachments.removeAll { fileIDs.contains($0.id) }
                    releasedFiles = !imageIDs.isEmpty || !fileIDs.isEmpty
                }
                didAccept(prepared.payload, session)
                claim.cancellation.peerInput?.accepted()
                // A transcript projection can normalize the published row. Dispatch owns
                // the original payload now, so nothing reads back that representation.
                owner.presentation.bindingChanged(session)
            }
        )
    }
}
