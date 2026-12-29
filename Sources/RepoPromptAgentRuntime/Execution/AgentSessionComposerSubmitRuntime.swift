import Foundation

/// A peer editor owns its own text. The writer keeps this receipt until queued input
/// is handed off or withdrawn. No window or presenter is required for local input.
@MainActor
package protocol AgentPeerComposerInput: AnyObject {
    func isCurrent(for session: AgentTabSession) -> Bool
    func accepted()
    func restore()
}

/// Immutable value receipt describing an admitted composer submission attempt.
package struct AgentComposerSubmitReceipt: Equatable {
    package let attemptID: UUID
    package let sourceTabID: UUID
    package let sourceTabSessionIdentity: ObjectIdentifier
    package let draftMutationGeneration: UInt64
    package let route: AgentComposerSubmitTarget.Route
    package let draftOrigin: AgentComposerSubmitAttempt.DraftOrigin
    package let expectedWriterIdentity: AgentSessionRuntimeStore.WriterIdentity?

    package init(
        attempt: AgentComposerSubmitAttempt,
        draftMutationGeneration: UInt64
    ) {
        attemptID = attempt.id
        sourceTabID = attempt.sourceTabID
        sourceTabSessionIdentity = attempt.sourceTabSessionIdentity
        self.draftMutationGeneration = draftMutationGeneration
        route = attempt.target.route
        draftOrigin = attempt.draftOrigin
        expectedWriterIdentity = attempt.target.expectedWriterIdentity
    }
}

/// A transient claim retains the source of the draft. Execution uses the existing source writer
/// or the one exact destination writer installed by the first-send handoff.
@MainActor
package struct AgentSessionComposerSubmitClaim {
    package let attempt: AgentComposerSubmitAttempt
    package let sourceSession: AgentTabSession
    package let scope: AgentSessionRuntimeStore.Scope
    package let command: AgentSessionRuntimeStore.Command?
    package let cancellation: AgentComposerStartCancellation

    package var receipt: AgentComposerSubmitReceipt {
        cancellation.receipt
    }

    fileprivate init(
        attempt: AgentComposerSubmitAttempt,
        sourceSession: AgentTabSession,
        scope: AgentSessionRuntimeStore.Scope,
        command: AgentSessionRuntimeStore.Command?,
        cancellation: AgentComposerStartCancellation
    ) {
        self.attempt = attempt
        self.sourceSession = sourceSession
        self.scope = scope
        self.command = command
        self.cancellation = cancellation
    }

    package func ownsInput(to session: AgentTabSession) -> Bool {
        scope.submissions.isCurrent(self) && cancellation.runTarget === session && scope.sessions[session.tabID] === session
            && cancellation.peerInput?.isCurrent(for: session) != false
    }
}

package enum AgentSessionComposerSubmitClaimRejection: Equatable {
    case missingSession
    case sourceSessionIdentityMismatch
    case activeAttemptExists(activeAttemptID: UUID)
    case targetRejected(reason: String)
    case initialWorktreePreparationInProgress
    case executionLocationChangeInProgress

    package var diagnosticReason: String {
        switch self {
        case .missingSession: "missing_session"
        case .sourceSessionIdentityMismatch: "source_session_identity_mismatch"
        case .activeAttemptExists: "existing_claim"
        case let .targetRejected(reason): reason
        case .initialWorktreePreparationInProgress: "initial_worktree_preparation_in_progress"
        case .executionLocationChangeInProgress: "execution_location_change_in_progress"
        }
    }
}

package enum AgentSessionComposerSubmitClaimResult {
    case claimed(AgentSessionComposerSubmitClaim)
    case rejected(AgentSessionComposerSubmitClaimRejection)
}

/// The sole check-and-mutate body for the session's existing submission claim. Local focus,
/// draft and creation-target checks remain presentation inputs; programmatic targets use only
/// an admitted writer. This is not a second submission ledger or a run-lifecycle owner.
@MainActor
package final class AgentSessionComposerSubmitRuntime {
    private weak var scope: AgentSessionRuntimeStore.Scope?
    package var freshTaskRoutingStorageByTabID: [UUID: (requestID: UUID, payload: Any)] = [:]

    package init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    package func programmaticTarget(_ command: AgentSessionRuntimeStore.Command) -> AgentComposerSubmitTarget? {
        guard let scope, command.writer.scope === scope, command.isCurrent else { return nil }
        let session = command.writer.session
        guard !session.isComposerSubmissionInFlight, !session.isPreparingInitialWorktree,
              !session.isChangingExecutionLocation,
              !session.runState.isActive || session.runID != nil else { return nil }
        return AgentComposerSubmitTarget(
            tabID: session.tabID, route: .existingAgentSession,
            expectedSourceTabSessionIdentity: ObjectIdentifier(session),
            expectedSourceAgentSessionID: command.identity.sessionID,
            expectedPersistentBindingIdentity: command.writer.binding,
            expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
            expectedRunState: session.runState, expectedRunID: session.runID,
            expectedRunAttemptID: session.activeRunAttemptID,
            expectedSubmissionToken: session.composerSubmissionToken,
            expectedInitialStartLocation: nil, expectedWriterIdentity: command.identity
        )
    }

    package func claim(
        _ attempt: AgentComposerSubmitAttempt,
        command suppliedCommand: AgentSessionRuntimeStore.Command? = nil,
        presentationRejection: String? = nil,
        publishesPresentation: Bool = true,
        awaitsExecutor: Bool = false,
        allowsPendingStartWithdrawal: Bool = true
    ) -> AgentSessionComposerSubmitClaimResult {
        let target = attempt.target
        guard let scope, let session = scope.sessions[target.tabID] else { return .rejected(.missingSession) }
        guard ObjectIdentifier(session) == attempt.sourceTabSessionIdentity else { return .rejected(.sourceSessionIdentityMismatch) }
        if let routing = freshTaskRoutingStorageByTabID[target.tabID] {
            return .rejected(.activeAttemptExists(activeAttemptID: routing.requestID))
        }
        if let pending = session.composerStartCancellation { return .rejected(.activeAttemptExists(activeAttemptID: pending.attemptID)) }
        if let active = session.activeComposerSubmitAttempt { return .rejected(.activeAttemptExists(activeAttemptID: active.id)) }
        guard !scope.isRetiring, !scope.hasReleasedWriterClaims else { return .rejected(.targetRejected(reason: "writer_retiring")) }
        if scope.isAwaitingWorkspaceAdoption || session.isAwaitingWorkspaceAdoption || session.restorationAdmissionFailureMessage != nil {
            return .rejected(.targetRejected(reason: "restoration_unavailable"))
        }
        guard session.composerSubmissionToken == target.expectedSubmissionToken else { return .rejected(.targetRejected(reason: "submission_token_mismatch")) }
        if let presentationRejection { return .rejected(.targetRejected(reason: presentationRejection)) }

        let command: AgentSessionRuntimeStore.Command?
        switch target.route {
        case .existingAgentSession:
            guard let id = target.expectedSourceAgentSessionID, session.activeAgentSessionID == id,
                  session.persistentSessionBindingIdentity == target.expectedPersistentBindingIdentity,
                  session.bindingTransitionGeneration == target.expectedBindingTransitionGeneration,
                  case let .unique(writer) = scope.resolveWriter(sessionID: id),
                  writer.scope === scope, writer.session === session,
                  target.expectedWriterIdentity == writer.identity,
                  let admitted = suppliedCommand ?? (try? writer.admitCommand().get()),
                  admitted.writer.scope === scope, admitted.writer.session === session,
                  admitted.identity == writer.identity, admitted.isCurrent
            else { return .rejected(.targetRejected(reason: "writer_unavailable")) }
            command = admitted
        case .createAgentSessionFromSourceTab:
            guard suppliedCommand == nil, !scope.isAwaitingWorkspaceAdoption, !session.isAwaitingWorkspaceAdoption,
                  session.activeAgentSessionID == nil,
                  target.expectedSourceAgentSessionID == nil, session.persistentSessionBindingIdentity == nil,
                  !session.bindingTransitionInProgress,
                  session.bindingTransitionGeneration == target.expectedBindingTransitionGeneration,
                  session.runState == target.expectedRunState, !session.runState.isActive,
                  session.runID == nil, target.expectedRunID == nil,
                  session.activeRunAttemptID == nil, target.expectedRunAttemptID == nil
            else { return .rejected(.targetRejected(reason: "unlinked_source_has_run_identity")) }
            command = nil
        }
        if session.isPreparingInitialWorktree { return .rejected(.initialWorktreePreparationInProgress) }
        if session.isChangingExecutionLocation { return .rejected(.executionLocationChangeInProgress) }
        // Install the exact cancellation capability before either observer-visible publication.
        let cancellation = AgentComposerStartCancellation(attempt: attempt, source: session, runtime: self, awaitsExecutor: awaitsExecutor, allowsPendingStartWithdrawal: allowsPendingStartWithdrawal)
        session.composerStartCancellation = cancellation
        session.activeComposerSubmitAttempt = attempt
        session.composerSubmissionToken = UUID()
        let claim = AgentSessionComposerSubmitClaim(
            attempt: attempt, sourceSession: session,
            scope: scope, command: command, cancellation: cancellation
        )
        if publishesPresentation { scope.presentation.composerClaimChanged(session) }
        return .claimed(claim)
    }

    package func isCurrent(_ claim: AgentSessionComposerSubmitClaim) -> Bool {
        guard let scope, claim.scope === scope, !scope.isRetiring, !scope.hasReleasedWriterClaims,
              ObjectIdentifier(claim.sourceSession) == claim.attempt.sourceTabSessionIdentity,
              scope.sessions[claim.attempt.sourceTabID] === claim.sourceSession,
              claim.sourceSession.activeComposerSubmitAttempt?.id == claim.attempt.id,
              claim.sourceSession.composerStartCancellation === claim.cancellation,
              !claim.cancellation.isWithdrawn else { return false }
        if let command = claim.command { return command.isCurrent }
        guard claim.attempt.target.route == .createAgentSessionFromSourceTab,
              !claim.sourceSession.bindingTransitionInProgress else { return false }
        if claim.sourceSession.activeAgentSessionID != nil {
            return firstSendWriter(for: claim)?.session === claim.sourceSession
        }
        return claim.cancellation.destinationWriterIdentity == nil || firstSendWriter(for: claim) != nil
    }

    /// Capture the editor's submitted input even if the draft store has yet to receive that text.
    /// A matching stored draft can then be cleared without consuming newer typing.
    package func captureSubmittedDraft(_ claim: AgentSessionComposerSubmitClaim) {
        guard claim.attempt.draftOrigin == .session, isCurrent(claim) else { return }
        claim.cancellation.oweDraftRestoration(claim.attempt.rawDraftSnapshot)
        clearSubmittedDraft(claim)
    }

    /// Record this claim's own draft consumption before publishing the empty composer. Later
    /// rejection can distinguish that mutation from unrelated user typing without a new ledger.
    @discardableResult
    package func clearSubmittedDraft(_ claim: AgentSessionComposerSubmitClaim) -> Bool {
        guard claim.attempt.draftOrigin == .session, let scope, isCurrent(claim), claim.scope === scope,
              claim.sourceSession.draftMutationGeneration == claim.receipt.draftMutationGeneration,
              claim.sourceSession.draftText == claim.attempt.rawDraftSnapshot else { return false }
        claim.cancellation.oweDraftRestoration(claim.attempt.rawDraftSnapshot)
        claim.cancellation.ownedDraftClearGeneration = claim.sourceSession.draftMutationGeneration
            &+ (claim.sourceSession.draftText.isEmpty ? 0 : 1)
        scope.drafts.write(tabID: claim.sourceSession.tabID, text: "")
        return true
    }

    /// Cleanup never requires new-command admission. It may release a retired or replaced
    /// originating object, but cannot clear a different object's or newer attempt's claim.
    @discardableResult
    package func release(_ claim: AgentSessionComposerSubmitClaim) -> Bool {
        guard let scope, claim.scope === scope,
              ObjectIdentifier(claim.sourceSession) == claim.attempt.sourceTabSessionIdentity,
              claim.sourceSession.composerStartCancellation === claim.cancellation else { return false }
        claim.cancellation.release()
        return true
    }

    package func alias(
        _ claim: AgentSessionComposerSubmitClaim,
        to destination: AgentTabSession,
        requirement: AgentSessionRuntimeStore.CommandRequirement = .restored
    ) -> Bool {
        guard isCurrent(claim), let scope, scope.sessions[destination.tabID] === destination,
              claim.attempt.target.route == .createAgentSessionFromSourceTab, claim.sourceSession !== destination,
              claim.sourceSession.activeAgentSessionID == nil, claim.cancellation.destinationWriterIdentity == nil,
              destination.composerStartCancellation == nil,
              let id = destination.activeAgentSessionID,
              case let .unique(writer) = scope.resolveWriter(sessionID: id),
              writer.scope === scope, writer.session === destination,
              case .success = writer.admitCommand(requirement),
              !destination.runState.isActive, destination.activeRunOwnership == nil else { return false }
        claim.cancellation.alias(to: destination, identity: writer.identity)
        destination.composerStartCancellation = claim.cancellation
        destination.noteMonitorObservationInputsChanged()
        scope.presentation.composerClaimChanged(destination)
        return true
    }

    /// First-save admission consumes this writer; the queued input keeps its exact
    /// incarnation when the same writer becomes eligible for restored execution.
    package func bindFirstSendInPlace(_ claim: AgentSessionComposerSubmitClaim, writer: AgentSessionRuntimeStore.Writer) {
        precondition(claim.command == nil && claim.scope === scope && writer.scope === scope)
        precondition(writer.session === claim.sourceSession && claim.cancellation.destinationWriterIdentity == nil)
        claim.cancellation.captureSourceWriter(writer.identity)
    }

    private func firstSendWriter(for claim: AgentSessionComposerSubmitClaim) -> AgentSessionRuntimeStore.Writer? {
        guard let scope, claim.scope === scope,
              let session = claim.cancellation.runTarget, session.composerStartCancellation === claim.cancellation,
              let identity = claim.cancellation.destinationWriterIdentity ?? claim.cancellation.sourceWriterIdentity,
              let writer = scope.originatingWriter(identity: identity, session: session),
              writer.isCurrent else { return nil }
        return writer
    }

    package func commitFirstSendCreation(
        _ handle: AgentSessionCreationHandle, claim: AgentSessionComposerSubmitClaim
    ) async -> AgentSessionSaveCoreResult {
        guard isCurrent(claim),
              let writer = firstSendWriter(for: claim), writer.session === handle.session
        else {
            return .deferred("The session creation owner changed.")
        }
        return await writer.scope.persistence.commitConfiguredCreation(handle, writer: writer)
    }

    package func dispatchCommand(
        for claim: AgentSessionComposerSubmitClaim, on session: AgentTabSession
    ) -> AgentSessionRuntimeStore.Command? {
        guard isCurrent(claim), claim.cancellation.peerInput?.isCurrent(for: session) != false else { return nil }
        let command = claim.command ?? firstSendWriter(for: claim).flatMap { try? $0.admitCommand().get() }
        guard let command, command.writer.session === session,
              session.composerStartCancellation === claim.cancellation, command.isCurrent else { return nil }
        return command
    }

    fileprivate func isCurrent(_ cancellation: AgentComposerStartCancellation, on session: AgentTabSession) -> Bool {
        guard let scope, !scope.isRetiring, !scope.hasReleasedWriterClaims,
              scope.sessions[session.tabID] === session,
              session.composerStartCancellation === cancellation else { return false }
        if let source = cancellation.source, scope.sessions[source.tabID] === source {
            guard source.composerStartCancellation === cancellation, !source.bindingTransitionInProgress,
                  cancellation.destination == nil || source.bindingTransitionGeneration == cancellation.sourceBindingGeneration,
                  source.activeComposerSubmitAttempt?.id == cancellation.attemptID else { return false }
            if let identity = cancellation.sourceWriterIdentity {
                guard let id = source.activeAgentSessionID,
                      case let .unique(writer) = scope.resolveWriter(sessionID: id),
                      writer.session === source, writer.identity == identity, writer.isCurrent else { return false }
            }
        } else {
            // After L2, the admitted destination owns its exact start even if the old compose
            // source closes first. This receipt never authorizes commands on a replacement source.
            guard cancellation.hasReleasedClaim, session === cancellation.destination else { return false }
        }
        if let destination = cancellation.destination {
            guard let id = destination.activeAgentSessionID,
                  scope.sessions[destination.tabID] === destination,
                  case let .unique(writer) = scope.resolveWriter(sessionID: id),
                  writer.session === destination, writer.identity == cancellation.destinationWriterIdentity,
                  writer.isCurrent else { return false }
        }
        return session === cancellation.source || session === cancellation.destination
    }

    fileprivate func restoreDraft(_ cancellation: AgentComposerStartCancellation, message: String = "Send cancelled. Your draft was restored.") {
        guard let scope else { return }
        if let peer = cancellation.peerInput {
            peer.restore()
            return
        }
        // Draft recovery is cleanup, not command admission. Preserve it after a rebind/retirement
        // on the originating object (or in pending-tab storage), never in a recycled tab object.
        if let current = scope.sessions[cancellation.sourceTabID], ObjectIdentifier(current) != cancellation.sourceObjectIdentity { return }
        guard let draft = cancellation.takeOwedDraft() else { return }
        scope.drafts.restore(tabID: cancellation.sourceTabID, text: draft, message: message, strategy: .prependAlways)
    }

    fileprivate func withdrawOptimisticInput(_ cancellation: AgentComposerStartCancellation) {
        guard let scope, let session = cancellation.runTarget,
              scope.sessions[session.tabID] === session,
              let itemID = cancellation.optimisticUserItemID else { return }
        if let index = session.items.firstIndex(where: { $0.id == itemID }) {
            let row = session.items[index]
            // A first send can publish on another tab. Only the original composer owns
            // its workflow. A text-only submission may have consumed it before Stop.
            let source = cancellation.source.flatMap { scope.sessions[$0.tabID] === $0 ? $0 : nil }
            let restoreWorkflow = cancellation.peerInput == nil && cancellation.sourceWorkflow != nil && source?.selectedWorkflow == nil
                && source?.userWorkflowSelectionMutationGeneration == cancellation.sourceWorkflowGeneration
            if restoreWorkflow || !row.attachments.isEmpty || !row.taggedFileAttachments.isEmpty {
                let generation = session.bindingTransitionGeneration
                scope.drafts.restoreRejectedSubmission(
                    session: source ?? session, draftText: source == nil ? "" : cancellation.takeOwedDraft() ?? "",
                    attachments: row.attachments, taggedFiles: row.taggedFileAttachments,
                    workflow: source == nil ? nil : cancellation.sourceWorkflow,
                    workflowMutationGeneration: cancellation.sourceWorkflowGeneration,
                    message: "Send cancelled. Your draft was restored."
                )
                guard isCurrent(cancellation, on: session), session.bindingTransitionGeneration == generation,
                      session.items.indices.contains(index), session.items[index].id == itemID else { return }
            }
            let membership = scope.membership(of: session)
            if let removed = session.removeItem(at: index), membership?.isCurrent == true {
                cancellation.didRemoveOptimisticInput(removed, from: session)
            }
        }
        session.pendingTurnRuntimeAnchors.removeAll { $0.userItemID == itemID }
        session.isDirty = true
        scope.persistence.scheduleSave(for: session)
    }

    fileprivate func unpublish(_ cancellation: AgentComposerStartCancellation) {
        guard let scope, let source = cancellation.source,
              source.composerStartCancellation === cancellation else { return }
        if source.activeComposerSubmitAttempt?.id == cancellation.attemptID { source.activeComposerSubmitAttempt = nil }
        scope.presentation.composerStartWithdrawn(source, attemptID: cancellation.attemptID)
        scope.presentation.composerClaimChanged(source)
    }

    fileprivate func finalize(_ cancellation: AgentComposerStartCancellation) {
        guard let scope else { return }
        // Remove the capability before unpublishing; exact-object cleanup cannot erase a successor.
        if let source = cancellation.source, source.composerStartCancellation === cancellation {
            source.composerStartCancellation = nil
            if source.activeComposerSubmitAttempt?.id == cancellation.attemptID { source.activeComposerSubmitAttempt = nil }
            source.noteMonitorObservationInputsChanged()
            scope.presentation.composerClaimChanged(source)
        }
        if let destination = cancellation.destination, destination.composerStartCancellation === cancellation {
            destination.composerStartCancellation = nil
            destination.noteMonitorObservationInputsChanged()
            scope.presentation.composerClaimChanged(destination)
        }
    }

    /// Reconstruct only the cleanup receipt used by the existing pending-composer UI. A bound
    /// cleanup receipt has no command and cannot be submitted as an existing-session claim.
    package func cleanupClaim(attempt: AgentComposerSubmitAttempt, session: AgentTabSession) -> AgentSessionComposerSubmitClaim? {
        guard let scope, scope.sessions[attempt.sourceTabID] === session,
              ObjectIdentifier(session) == attempt.sourceTabSessionIdentity,
              session.activeComposerSubmitAttempt?.id == attempt.id,
              let cancellation = session.composerStartCancellation, cancellation.attemptID == attempt.id else { return nil }
        return .init(attempt: attempt, sourceSession: session, scope: scope, command: nil, cancellation: cancellation)
    }
}

/// One claim's pre-prologue cancellation receipt, not a second run-lifecycle owner. Sessions and
/// producers share this identity; all back references are weak. Only the real producer's release
/// acknowledges drain, even when Stop has already withdrawn its visible claim.
/// Inherit main actor isolation from AgentComposerStartCancelling.
package final class AgentComposerStartCancellation: AgentComposerStartCancelling {
    fileprivate let receipt: AgentComposerSubmitReceipt
    package var attemptID: UUID {
        receipt.attemptID
    }

    package var sourceTabID: UUID {
        receipt.sourceTabID
    }

    package var sourceObjectIdentity: ObjectIdentifier {
        receipt.sourceTabSessionIdentity
    }

    package private(set) var sourceWriterIdentity: AgentSessionRuntimeStore.WriterIdentity?
    package private(set) weak var source: AgentTabSession?
    package private(set) weak var destination: AgentTabSession?
    package private(set) var destinationWriterIdentity: AgentSessionRuntimeStore.WriterIdentity?
    private weak var runtime: AgentSessionComposerSubmitRuntime?
    private let allowsPendingStartWithdrawal: Bool
    private let originatingSteerAttempt: (runID: UUID, attemptID: UUID)?
    private var preparationOwners: Set<ObjectIdentifier> = []
    fileprivate let sourceBindingGeneration: UInt64
    fileprivate let sourceWorkflow: AgentWorkflowDefinition?
    fileprivate let sourceWorkflowGeneration: UInt64
    private var owedDraft: String?
    package var peerInput: (any AgentPeerComposerInput)?
    private var stopFence: AgentRunStartStopFence
    package private(set) var optimisticUserItemID: UUID?
    private var previousUserActivity: (sent: Bool, date: Date?, revision: Int)?
    private var executorEntered: Bool
    private var executionClaimed = false
    private var releaseRequested = false
    private var producerCount = 0
    package private(set) var isWithdrawn = false
    private let originatedOnActiveRun: Bool
    private var transferredToActiveRunQueue = false
    package private(set) var didLaunch = false
    package private(set) var hasAdmittedProducer = false
    package private(set) var didRestoreDraft = false
    package fileprivate(set) var ownedDraftClearGeneration: UInt64?
    package private(set) var isFinalized = false
    package let finalized = AgentSessionLinkStopSignal<Void>()

    fileprivate init(attempt: AgentComposerSubmitAttempt, source: AgentTabSession, runtime: AgentSessionComposerSubmitRuntime, awaitsExecutor: Bool, allowsPendingStartWithdrawal: Bool) {
        receipt = AgentComposerSubmitReceipt(attempt: attempt, draftMutationGeneration: source.draftMutationGeneration)
        sourceBindingGeneration = source.bindingTransitionGeneration
        sourceWorkflow = source.selectedWorkflow
        sourceWorkflowGeneration = source.userWorkflowSelectionMutationGeneration
        sourceWriterIdentity = attempt.target.expectedWriterIdentity
        self.source = source
        self.runtime = runtime
        self.allowsPendingStartWithdrawal = allowsPendingStartWithdrawal
        if attempt.target.expectedRunState.isActive, let runID = attempt.target.expectedRunID,
           let attemptID = attempt.target.expectedRunAttemptID
        {
            originatingSteerAttempt = (runID, attemptID)
        } else {
            originatingSteerAttempt = nil
        }
        executorEntered = !awaitsExecutor
        stopFence = AgentRunStartStopFence(session: source)
        originatedOnActiveRun = source.runState.isActive || source.activeRunOwnership != nil
    }

    package var allowsActiveRunStopClassification: Bool {
        didLaunch || originatedOnActiveRun
    }

    private var hasHandedOffInput: Bool {
        didLaunch || transferredToActiveRunQueue
    }

    package var runTarget: AgentTabSession? {
        destination ?? source
    }

    fileprivate var hasReleasedClaim: Bool {
        releaseRequested
    }

    package func awaitFinalization(timeout: TimeInterval = AgentRunStopState.managedStopDeadlineSeconds) async -> Bool {
        if isFinalized { return true }
        let result = AgentSessionLinkStopSignal<Bool>()
        Task { [finalized] in await finalized.value()
            result.finish(true)
        }
        let deadline = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
            result.finish(false)
        }
        defer { deadline.cancel() }
        return await result.value()
    }

    /// Cancel only an uncommitted presentation input, including a prospective steer. This is
    /// not Stop on the existing run and must not invalidate its continuation generations.
    @discardableResult
    package func cancelPresentedInput(on session: AgentTabSession) -> Bool {
        guard session === source, session.composerStartCancellation === self,
              optimisticUserItemID == nil, !isWithdrawn, !isFinalized else { return false }
        isWithdrawn = true
        runtime?.restoreDraft(self)
        runtime?.unpublish(self)
        if !executorEntered { releaseRequested = true }
        finalizeIfReleased()
        return true
    }

    /// Departure may withdraw a local steer before its optimistic input is published, but not
    /// a fresh submission that has since handed ownership to its own admitted attempt.
    package func withdrawForPresentationDeparture(on session: AgentTabSession) -> Bool {
        guard !hasAdmittedProducer else { return false }
        if withdraw(on: session) { return true }
        guard allowsPendingStartWithdrawal, let originatingSteerAttempt,
              session.runState.isActive, session.runID == originatingSteerAttempt.runID,
              session.activeRunAttemptID == originatingSteerAttempt.attemptID else { return false }
        return cancelPresentedInput(on: session)
    }

    package func beginExecution() -> Bool {
        guard !executionClaimed, !isWithdrawn, !isFinalized else { return false }
        executionClaimed = true
        executorEntered = true
        return true
    }

    package func oweDraftRestoration(_ text: String) {
        guard !didRestoreDraft, !isWithdrawn, !isFinalized else { return }
        owedDraft = text
    }

    package func restoreOwedDraftIfNeeded(message: String = "Send cancelled. Your draft was restored.") {
        runtime?.restoreDraft(self, message: message)
    }

    package func takeOwedDraftForRecovery() -> String? {
        takeOwedDraft()
    }

    fileprivate func takeOwedDraft() -> String? {
        guard let text = owedDraft else { return nil }
        owedDraft = nil
        didRestoreDraft = true
        return text
    }

    fileprivate func captureSourceWriter(_ identity: AgentSessionRuntimeStore.WriterIdentity) {
        precondition(sourceWriterIdentity == nil)
        sourceWriterIdentity = identity
    }

    fileprivate func alias(to session: AgentTabSession, identity: AgentSessionRuntimeStore.WriterIdentity) {
        destination = session
        destinationWriterIdentity = identity
        stopFence = AgentRunStartStopFence(session: session)
    }

    package func pendingStartFence(for session: AgentTabSession) -> AgentRunStartStopFence? {
        guard session === runTarget, !isWithdrawn, !isFinalized,
              runtime?.isCurrent(self, on: session) == true else { return nil }
        // L2 handoff: the caller has just rechecked its claim in this same actor turn. Refresh
        // here, never inside the deferred producer; internal preparation cancels are not Stop.
        stopFence = AgentRunStartStopFence(session: session)
        return stopFence
    }

    package func recordOptimisticInput(_ itemID: UUID, on session: AgentTabSession) {
        guard session === runTarget, !isWithdrawn else { return }
        optimisticUserItemID = itemID
        // Only pre-append registration has evidence of the preceding user turn.
        previousUserActivity = session.liveItemIDs.contains(itemID) ? nil
            : (session.hasSentFirstMessage, session.lastUserMessageAt, session.sourceItemsRevision)
    }

    func didRemoveOptimisticInput(_ item: AgentChatItem, from session: AgentTabSession) {
        // Require exactly the observed append and removal. Never overwrite a later turn.
        guard session === runTarget, item.id == optimisticUserItemID, item.kind == .user,
              let previousUserActivity, session.sourceItemsRevision == previousUserActivity.revision &+ 2,
              !session.liveItemIDs.contains(item.id), session.lastUserMessageAt == item.timestamp
        else { return }
        session.hasSentFirstMessage = previousUserActivity.sent
        session.lastUserMessageAt = previousUserActivity.date
    }

    package func ownsInitialPreparation(on session: AgentTabSession) {
        preparationOwners.insert(ObjectIdentifier(session))
    }

    package func canWithdraw(on session: AgentTabSession) -> Bool {
        guard allowsPendingStartWithdrawal, !isWithdrawn, !hasHandedOffInput, !isFinalized, let target = runTarget,
              !target.runState.isActive, target.activeRunOwnership == nil, !target.bindingTransitionInProgress,
              !session.isChangingExecutionLocation, !session.selfCompactState.blocksManagedStop,
              !session.isPreparingInitialWorktree || preparationOwners.contains(ObjectIdentifier(session)),
              runtime?.isCurrent(self, on: session) == true else { return false }
        return true
    }

    /// Called only after exact local/managed Stop admission, without a suspension.
    @discardableResult
    package func withdraw(on session: AgentTabSession) -> Bool {
        guard canWithdraw(on: session) else { return false }
        isWithdrawn = true
        source?.stopState.invalidateScheduledStarts()
        if let destination, destination !== source { destination.stopState.invalidateScheduledStarts() }
        runtime?.withdrawOptimisticInput(self)
        runtime?.restoreDraft(self)
        runtime?.unpublish(self)
        // A queued executor which never entered has no effects to join. It will fail its first
        // guard if it arrives late. An entered executor must release its own suspended effects.
        if !executorEntered { releaseRequested = true }
        finalizeIfReleased()
        return true
    }

    /// The runner installs ownership synchronously before publishing running. Never restore an
    /// input after that handoff, even if its composer executor has not returned yet.
    package func runAttemptBegan(on session: AgentTabSession) {
        guard !isWithdrawn, !isFinalized, session === runTarget else { return }
        didLaunch = true
        finalizeIfReleased()
    }

    /// Register before creating a child task, not on its first scheduled actor turn.
    package func retainProducer() {
        producerCount += 1
    }

    package func admitProducer(transferringToActiveRunQueue: Bool = false) {
        hasAdmittedProducer = true
        if transferringToActiveRunQueue, originatedOnActiveRun {
            transferredToActiveRunQueue = true
        }
        retainProducer()
    }

    package func releaseProducer() {
        precondition(producerCount > 0)
        producerCount -= 1
        finalizeIfReleased()
    }

    fileprivate func release() {
        releaseRequested = true
        finalizeIfReleased()
    }

    private func finalizeIfReleased() {
        guard releaseRequested, producerCount == 0 || (hasHandedOffInput && !isWithdrawn), !isFinalized else { return }
        isFinalized = true
        runtime?.finalize(self)
        finalized.finish(())
    }
}
