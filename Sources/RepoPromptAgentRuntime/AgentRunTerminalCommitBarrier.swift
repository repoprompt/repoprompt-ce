import Foundation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package struct AgentRunTerminalCommitRevision: Equatable {
    package let commitID: UUID
    package let ownership: AgentRunOwnership
    package let terminalState: AgentSessionRunState
    package let failureReason: DomainAgentRunSnapshot.FailureReason?
    package let expectedRunID: UUID?
    package let sourceItemsRevision: Int
    package let assistantDeltaFlushGeneration: UInt64
    package let providerDrainGeneration: UInt64
    package let mcpPublicationEnvelope: AgentRunTerminalPublicationEnvelope?
    package let successorKind: AgentRunEpochTransitionKind?
    package let providerSuccessorID: UUID?

    package init(
        commitID: UUID,
        ownership: AgentRunOwnership,
        terminalState: AgentSessionRunState,
        failureReason: DomainAgentRunSnapshot.FailureReason?,
        expectedRunID: UUID?,
        sourceItemsRevision: Int,
        assistantDeltaFlushGeneration: UInt64,
        providerDrainGeneration: UInt64,
        mcpPublicationEnvelope: AgentRunTerminalPublicationEnvelope?,
        successorKind: AgentRunEpochTransitionKind?,
        providerSuccessorID: UUID?
    ) {
        self.commitID = commitID
        self.ownership = ownership
        self.terminalState = terminalState
        self.failureReason = failureReason
        self.expectedRunID = expectedRunID
        self.sourceItemsRevision = sourceItemsRevision
        self.assistantDeltaFlushGeneration = assistantDeltaFlushGeneration
        self.providerDrainGeneration = providerDrainGeneration
        self.mcpPublicationEnvelope = mcpPublicationEnvelope
        self.successorKind = successorKind
        self.providerSuccessorID = providerSuccessorID
    }
}

@MainActor
package final class AgentRunTerminalCommitBarrier {
    package struct ProviderSuccessor {
        package let id: UUID
        let transitionKind: AgentRunEpochTransitionKind
        let consumeAfterPublication: (
            AgentRunTerminalCommitRevision,
            AgentRunTerminalPublicationResult
        ) -> Bool

        package init(
            id: UUID,
            transitionKind: AgentRunEpochTransitionKind,
            consumeAfterPublication: @escaping (AgentRunTerminalCommitRevision, AgentRunTerminalPublicationResult) -> Bool
        ) {
            self.id = id
            self.transitionKind = transitionKind
            self.consumeAfterPublication = consumeAfterPublication
        }
    }

    package enum TerminalAnchor {
        case automatic
        case none
        case exact(UUID)
    }

    package struct Request {
        // This request carries no concrete app session class. Its domain command values
        // carry no settlement authority; the exact-object binding applies them
        // through host-owned capabilities.
        let binding: any AgentRunTerminalSessionBinding
        let ownership: AgentRunOwnership
        let expectedRunID: UUID?
        let terminalState: AgentSessionRunState
        let source: String
        let completion: DomainAgentRunCancellationCompletion
        let errorText: String?
        let failureReason: DomainAgentRunSnapshot.FailureReason?
        let attachmentReservationID: UUID?
        let attachmentDisposition: DomainAgentRunAttachmentTurnDisposition
        let finalizeNonCodexUsage: Bool
        let supportsFollowUp: Bool
        let providerSuccessor: ProviderSuccessor?
        let notifyTurnComplete: Bool
        let classifiesQuietCheckIn: Bool
        let terminalAnchor: TerminalAnchor
        let providerDrainGeneration: UInt64
        let providerBuffersAreDrained: () -> Bool
        let prepareProviderState: () -> (@MainActor () async -> Void)?
        let postCommit: (_ revision: AgentRunTerminalCommitRevision, _ publicationResult: AgentRunTerminalPublicationResult) -> Void

        package init(
            binding: any AgentRunTerminalSessionBinding,
            ownership: AgentRunOwnership,
            expectedRunID: UUID?,
            terminalState: AgentSessionRunState,
            source: String,
            completion: DomainAgentRunCancellationCompletion = .terminalPublished,
            errorText: String? = nil,
            failureReason: DomainAgentRunSnapshot.FailureReason? = nil,
            attachmentReservationID: UUID? = nil,
            attachmentDisposition: DomainAgentRunAttachmentTurnDisposition,
            finalizeNonCodexUsage: Bool,
            supportsFollowUp: Bool,
            providerSuccessor: ProviderSuccessor? = nil,
            notifyTurnComplete: Bool,
            classifiesQuietCheckIn: Bool = false,
            terminalAnchor: TerminalAnchor = .automatic,
            providerDrainGeneration: UInt64 = 0,
            providerBuffersAreDrained: @escaping () -> Bool = { true },
            prepareProviderState: @escaping () -> (@MainActor () async -> Void)? = { nil },
            postCommit: @escaping (_ revision: AgentRunTerminalCommitRevision, _ publicationResult: AgentRunTerminalPublicationResult) -> Void = { _, _ in }
        ) {
            self.binding = binding
            self.ownership = ownership
            self.expectedRunID = expectedRunID
            self.terminalState = terminalState
            self.source = source
            self.completion = completion
            self.errorText = errorText
            self.failureReason = failureReason
            self.attachmentReservationID = attachmentReservationID
            self.attachmentDisposition = attachmentDisposition
            self.finalizeNonCodexUsage = finalizeNonCodexUsage
            self.supportsFollowUp = supportsFollowUp
            self.providerSuccessor = providerSuccessor
            self.notifyTurnComplete = notifyTurnComplete
            self.classifiesQuietCheckIn = classifiesQuietCheckIn
            self.terminalAnchor = terminalAnchor
            self.providerDrainGeneration = providerDrainGeneration
            self.providerBuffersAreDrained = providerBuffersAreDrained
            self.prepareProviderState = prepareProviderState
            self.postCommit = postCommit
        }
    }

    private func recordTerminalBarrierState(_ active: Bool, request: Request) {
        #if DEBUG
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.MCPToolCall.publicationOwnershipState,
                EditFlowPerf.Dimensions(
                    status: "terminal_barrier",
                    outcome: request.terminalState.rawValue,
                    runID: request.expectedRunID?.uuidString,
                    providerActive: false,
                    networkScopeActive: false,
                    permitActive: false,
                    publicationPending: active,
                    terminalBarrier: active
                )
            )
        #endif
    }

    private var terminalTeardownTasks: [AgentRunOwnership: Task<Void, Never>] = [:]
    private var consumedProviderSuccessorIDs: Set<UUID> = []
    private var consumedProviderSuccessorOrder: [UUID] = []
    private let maxConsumedProviderSuccessorTombstones = 512

    private let perfRecorder: any AgentModePerfRecording

    package init(perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()) {
        self.perfRecorder = perfRecorder
    }

    @discardableResult
    package func commit(_ request: Request) async -> AgentRunTerminalCommitRevision? {
        let binding = request.binding
        let lifecycle = binding.lifecycle
        guard request.terminalState == .completed
            || request.terminalState == .cancelled
            || request.terminalState == .failed
        else {
            assertionFailure("Terminal commit requires a terminal run state")
            return nil
        }
        // Await only the existing completed-declaration FIFO before acquiring terminal ownership.
        // A reentrant Stop must be free to settle through this same lifecycle while delivery is
        // queued. The full duplicate/owner/run/drain prologue below revalidates after the await;
        // no pending-terminal queue or retry authority is introduced.
        var observationCutAllowsQuiet = true
        if request.terminalState == .completed, request.classifiesQuietCheckIn,
           !lifecycle.terminalCommitInProgress,
           lifecycle.lastTerminalCommitRevision?.ownership != request.ownership,
           validatesOwnership(request),
           binding.providerDrainGeneration == request.providerDrainGeneration,
           request.providerBuffersAreDrained(),
           let observations = binding.terminalObservations,
           observations.canFlushQuietToolObservations
        {
            observationCutAllowsQuiet = await observations.flushQuietToolObservations()
        }
        guard !lifecycle.terminalCommitInProgress else {
            recordRejection("commit_in_progress", request: request)
            return nil
        }
        if let existingRevision = lifecycle.lastTerminalCommitRevision,
           existingRevision.ownership == request.ownership
        {
            recordRejection("duplicate_commit", request: request)
            if lifecycle.lastTerminalPublicationResult?.isResolved != true {
                // Duplicate retry: records a result while no terminal commit is
                // in progress; the facade operation is intentionally unguarded.
                let retriedResult = await binding.publishTerminalCommit(
                    revision: existingRevision,
                    successorKind: existingRevision.successorKind
                )
                lifecycle.recordTerminalPublicationResult(retriedResult)
            }
            if let followUpInstruction = takeQueuedFollowUpIfReady(
                binding: binding,
                revision: existingRevision,
                publicationResult: lifecycle.lastTerminalPublicationResult
            ) {
                binding.startFollowUpRun(followUpInstruction)
            }
            if let providerSuccessor = request.providerSuccessor,
               providerSuccessor.id == existingRevision.providerSuccessorID,
               let publicationResult = lifecycle.lastTerminalPublicationResult
            {
                notifyProviderSuccessor(
                    providerSuccessor,
                    binding: binding,
                    revision: existingRevision,
                    publicationResult: publicationResult
                )
            }
            if let result = lifecycle.lastTerminalPublicationResult {
                binding.onSelfCompactTerminalSettled(revision: existingRevision, publicationResult: result) { [weak self] in
                    guard let self else { return false }
                    return terminalTeardownTasks[existingRevision.ownership] == nil
                }
            }
            return existingRevision
        }
        guard validatesOwnership(request) else {
            recordRejection("stale_ownership", request: request)
            return nil
        }
        guard binding.providerDrainGeneration == request.providerDrainGeneration else {
            recordRejection("stale_provider_drain_generation", request: request)
            return nil
        }
        guard request.providerBuffersAreDrained() else {
            assertionFailure("Provider-local terminal buffers must be drained before terminal commit")
            recordRejection("provider_buffers_pending", request: request)
            return nil
        }
        let terminalTurnID: UUID? = switch request.terminalAnchor {
        case .automatic: binding.terminalTurnID
        case .none: nil
        case let .exact(id): id
        }

        let acquiredTerminalCommitPhase = lifecycle.beginTerminalCommit()
        assert(acquiredTerminalCommitPhase, "Terminal commit phase acquisition must succeed after the in-progress guard")
        recordTerminalBarrierState(true, request: request)
        binding.flushPendingAssistantDelta()
        guard validatesOwnership(request) else {
            lifecycle.abortTerminalCommit()
            recordTerminalBarrierState(false, request: request)
            recordRejection("ownership_changed_during_drain", request: request)
            return nil
        }

        // The pre-acquisition FIFO cut precedes generic cleanup, which could otherwise terminalize
        // an undelivered native placeholder. Synchronous cleanup cannot confer owner/drain authority.
        guard validatesOwnership(request),
              binding.providerDrainGeneration == request.providerDrainGeneration,
              request.providerBuffersAreDrained()
        else {
            lifecycle.abortTerminalCommit()
            recordTerminalBarrierState(false, request: request)
            recordRejection("ownership_or_drain_changed_before_commit", request: request)
            return nil
        }

        binding.finalizeStreamingItems()
        binding.finalizePendingToolCalls(request.terminalState)
        if request.finalizeNonCodexUsage {
            binding.finalizeNonCodexTurnUsage()
        }

        let queuedInstruction = request.terminalState == .completed && request.supportsFollowUp
            ? binding.queuedFollowUp
            : nil
        let providerSuccessor = request.terminalState == .completed
            ? request.providerSuccessor
            : nil
        assert(
            queuedInstruction == nil || providerSuccessor == nil,
            "Generic and provider-specific successors must not drain from the same terminal commit"
        )
        let commitID = UUID()
        if queuedInstruction != nil || providerSuccessor != nil {
            binding.setFollowUpPending(true)
            if let queuedInstruction {
                lifecycle.reserveQueuedFollowUp(commitID: commitID, composerTurnID: queuedInstruction.queuedTurn?.id)
            }
        }

        let reviewCancellationReason = switch request.terminalState {
        case .completed:
            "Run completed before review decision"
        case .cancelled:
            "Run cancelled"
        case .failed:
            "Run failed"
        default:
            "Run finished"
        }
        binding.cancelPendingInteractions(reviewReason: reviewCancellationReason)
        binding.finalizeAttachments(
            reservationID: request.attachmentReservationID,
            disposition: request.attachmentDisposition
        )

        if let errorText = request.errorText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !errorText.isEmpty
        {
            binding.appendError(errorText)
        }

        // Cleanup hooks cannot confer seal authority. Repeat the exact owner/provider-drain fence
        // immediately before the mandatory complete-association check and synchronous classification.
        guard validatesOwnership(request),
              binding.providerDrainGeneration == request.providerDrainGeneration,
              request.providerBuffersAreDrained()
        else {
            if lifecycle.queuedFollowUpReservation?.commitID == commitID {
                lifecycle.invalidateQueuedFollowUpReservation()
                binding.setFollowUpPending(false)
            }
            lifecycle.abortTerminalCommit()
            recordTerminalBarrierState(false, request: request)
            recordRejection("ownership_or_drain_changed_before_commit", request: request)
            return nil
        }

        binding.sealQuietCheckIn(
            owner: request.ownership,
            terminalState: request.terminalState,
            normal: request.classifiesQuietCheckIn
                && observationCutAllowsQuiet
                && (binding.terminalObservations?.quietToolObservationsAreComplete() ?? true),
            hasSuccessor: queuedInstruction != nil || providerSuccessor != nil
        )
        let attemptTeardown = lifecycle.claimTerminalTeardown(
            ownership: request.ownership,
            terminalState: request.terminalState
        )
        let providerTeardown = request.prepareProviderState()
        let teardown: AgentRunAttemptTerminalResources.Teardown? = if attemptTeardown != nil || providerTeardown != nil {
            {
                await attemptTeardown?()
                await providerTeardown?()
            }
        } else {
            nil
        }
        binding.finishActiveState(
            ownership: request.ownership,
            terminalState: request.terminalState,
            source: request.source
        )
        binding.setAgentRunInactive()
        binding.prepareTerminalPublication()
        if let runID = request.expectedRunID, let terminalTurnID {
            binding.retainProcessRunIdentity(runID, terminalTurnID: terminalTurnID)
        }

        let successorKind: AgentRunEpochTransitionKind? = if queuedInstruction != nil {
            .relatedFollowUp
        } else {
            providerSuccessor?.transitionKind
        }
        // Resolved exactly once at settlement; the publication envelope is built
        // before the revision is stored, so the reason is threaded explicitly.
        let failureReason = resolveTerminalFailureReason(request: request, binding: binding)
        let revision = AgentRunTerminalCommitRevision(
            commitID: commitID,
            ownership: request.ownership,
            terminalState: request.terminalState,
            failureReason: failureReason,
            expectedRunID: request.expectedRunID,
            sourceItemsRevision: binding.sourceItemsRevision,
            assistantDeltaFlushGeneration: binding.assistantDeltaFlushGeneration,
            providerDrainGeneration: request.providerDrainGeneration,
            mcpPublicationEnvelope: binding.makeTerminalPublicationEnvelope(
                ownership: request.ownership,
                terminalState: request.terminalState,
                expectedRunID: request.expectedRunID,
                failureReason: failureReason
            ),
            successorKind: successorKind,
            providerSuccessorID: providerSuccessor?.id
        )
        lifecycle.stageTerminalRevision(revision)

        binding.updateBindings()
        if request.notifyTurnComplete {
            binding.notifyAgentTurnComplete()
        } else if request.terminalState == .failed {
            // Successors and queued follow-ups only exist for completed turns, so a failure is final.
            binding.notifyAgentTurnFailed(request.errorText ?? binding.latestFailureText)
        }
        binding.scheduleSave()
        let publicationResult = await binding.publishTerminalCommit(
            revision: revision,
            successorKind: successorKind
        )
        lifecycle.recordTerminalPublicationResult(publicationResult)
        let followUpInstruction = takeQueuedFollowUpIfReady(
            binding: binding,
            revision: revision,
            publicationResult: lifecycle.lastTerminalPublicationResult
        )
        if let providerSuccessor,
           let publicationResult = lifecycle.lastTerminalPublicationResult
        {
            notifyProviderSuccessor(
                providerSuccessor,
                binding: binding,
                revision: revision,
                publicationResult: publicationResult
            )
        }
        let teardownTask = registerTerminalTeardown(
            teardown,
            ownership: request.ownership,
            tabID: binding.tabID
        )
        lifecycle.completeTerminalCommit()
        recordTerminalBarrierState(false, request: request)
        request.postCommit(revision, publicationResult)

        if let followUpInstruction {
            binding.startFollowUpRun(followUpInstruction)
        }
        binding.onSelfCompactTerminalSettled(revision: revision, publicationResult: publicationResult) { [weak self] in
            guard let self else { return false }
            return terminalTeardownTasks[revision.ownership] == nil
        }
        if request.completion == .terminalTeardownCompleted {
            await teardownTask?.value
        }

        #if DEBUG
            perfRecorder.increment("run.terminal.commit.accepted", tabID: binding.tabID)
            perfRecorder.increment(
                "run.terminal.commit.accepted.\(request.terminalState.rawValue)",
                tabID: binding.tabID
            )
        #endif
        return revision
    }

    /// Settles the terminal failure classification for a commit. Runs after the
    /// transcript flush/finalization and after any request error item has been
    /// appended, so the failed-state text classification sees the same latest
    /// settled error text the publication snapshot projects today.
    private func resolveTerminalFailureReason(
        request: Request,
        binding: any AgentRunTerminalSessionBinding
    ) -> DomainAgentRunSnapshot.FailureReason? {
        switch request.terminalState {
        case .cancelled:
            return .cancelled
        case .failed:
            if let failureReason = request.failureReason {
                return failureReason
            }
            let settledFailureText = binding.latestFailureText
            return DomainAgentRunSnapshot.FailureReason.classify(status: .failed, statusText: settledFailureText)
        default:
            return nil
        }
    }

    private func notifyProviderSuccessor(
        _ providerSuccessor: ProviderSuccessor,
        binding: any AgentRunTerminalSessionBinding,
        revision: AgentRunTerminalCommitRevision,
        publicationResult: AgentRunTerminalPublicationResult
    ) {
        if case .accepted = publicationResult {
            guard binding.permitsTerminalSuccessor(revision: revision, publicationResult: publicationResult) else { return }
            guard !consumedProviderSuccessorIDs.contains(providerSuccessor.id) else {
                return
            }
            guard providerSuccessor.consumeAfterPublication(revision, publicationResult) else {
                return
            }
            consumedProviderSuccessorIDs.insert(providerSuccessor.id)
            consumedProviderSuccessorOrder.append(providerSuccessor.id)
            while consumedProviderSuccessorOrder.count > maxConsumedProviderSuccessorTombstones {
                let expiredID = consumedProviderSuccessorOrder.removeFirst()
                consumedProviderSuccessorIDs.remove(expiredID)
            }
            return
        }
        _ = providerSuccessor.consumeAfterPublication(revision, publicationResult)
    }

    private func takeQueuedFollowUpIfReady(
        binding: any AgentRunTerminalSessionBinding,
        revision: AgentRunTerminalCommitRevision,
        publicationResult: AgentRunTerminalPublicationResult?
    ) -> AgentRunPendingInstruction? {
        guard revision.successorKind != nil,
              revision.providerSuccessorID == nil,
              let reservation = binding.lifecycle.queuedFollowUpReservation,
              reservation.commitID == revision.commitID,
              let publicationResult
        else { return nil }
        switch publicationResult {
        case let .accepted(successorEpoch):
            guard binding.permitsTerminalSuccessor(revision: revision, publicationResult: publicationResult) else { return nil }
            if revision.mcpPublicationEnvelope != nil, successorEpoch == nil {
                return nil
            }
        case .rejected:
            return nil
        case .stale:
            break
        }
        // Neither a duplicate callback nor a fresh binding can take the next sibling
        // or clear a reservation transferred to another producer during publication.
        binding.lifecycle.invalidateQueuedFollowUpReservation()
        guard let first = binding.queuedFollowUp, first.queuedTurn?.id == reservation.composerTurnID else {
            binding.setFollowUpPending(false)
            return nil
        }
        if case .stale = publicationResult {
            binding.discardStaleFollowUp()
            binding.setFollowUpPending(false)
            return nil
        }
        if binding.terminalObservations?.deferQueuedFollowUp(revision) == true { return nil }
        return binding.removeFirstQueuedFollowUp()
    }

    /// Read-only settlement evidence for an idle-only provider transition. An idle label is not
    /// sufficient while an accepted attempt or any owned teardown for this tab remains.
    package func isSettled(tabID: UUID, lifecycle: AgentRunAttemptLifecycle, hasAcceptedWork: Bool) -> Bool {
        !lifecycle.terminalCommitInProgress && lifecycle.activeOwnership == nil && !hasAcceptedWork
            && !terminalTeardownTasks.keys.contains { $0.binding.tabID == tabID }
    }

    /// A snapshot of this owner's actual producers, not a tab lookup performed after an await.
    /// Capturing is allowed only after terminal publication leaves the active commit phase.
    /// Joining cannot cancel a producer or adopt a later same-tab teardown.
    package struct TeardownReceipt {
        package let ownerships: [AgentRunOwnership]
        fileprivate let tasks: [Task<Void, Never>]

        package func waitForCompletion() async {
            for task in tasks {
                await task.value
            }
        }
    }

    package func captureTerminalTeardown(tabID: UUID, lifecycle: AgentRunAttemptLifecycle) -> TeardownReceipt? {
        guard !lifecycle.terminalCommitInProgress, lifecycle.activeOwnership == nil else { return nil }
        let captured = terminalTeardownTasks.filter { $0.key.binding.tabID == tabID }
        return TeardownReceipt(ownerships: Array(captured.keys), tasks: Array(captured.values))
    }

    package func awaitTerminalPublication(
        for ownership: AgentRunOwnership,
        lifecycle: AgentRunAttemptLifecycle
    ) async {
        while lifecycle.terminalCommitInProgress {
            if let revision = lifecycle.lastTerminalCommitRevision,
               revision.ownership != ownership
            {
                return
            }
            await Task.yield()
        }
    }

    package func awaitTerminalTeardown(
        for ownership: AgentRunOwnership,
        lifecycle: AgentRunAttemptLifecycle
    ) async {
        await awaitTerminalPublication(for: ownership, lifecycle: lifecycle)
        // The task is keyed by the captured attempt, not by the mutable live binding revision.
        // A rebind during publication must not erase the original cleanup evidence.
        await terminalTeardownTasks[ownership]?.value
    }

    private func registerTerminalTeardown(
        _ teardown: AgentRunAttemptTerminalResources.Teardown?,
        ownership: AgentRunOwnership,
        tabID: UUID
    ) -> Task<Void, Never>? {
        guard let teardown else { return nil }
        let task = Task { @MainActor [weak self] in
            #if DEBUG
                self?.perfRecorder.increment("run.terminal.teardown.started", tabID: tabID)
            #endif
            await teardown()
            #if DEBUG
                self?.perfRecorder.increment("run.terminal.teardown.completed", tabID: tabID)
            #endif
            self?.terminalTeardownTasks[ownership] = nil
        }
        terminalTeardownTasks[ownership] = task
        return task
    }

    private func validatesOwnership(_ request: Request) -> Bool {
        request.binding.validatesOwnership(
            request.ownership,
            expectedRunID: request.expectedRunID
        )
    }

    private func recordRejection(_ reason: String, request: Request) {
        #if DEBUG
            perfRecorder.increment("run.terminal.commit.rejected.\(reason)", tabID: request.binding.tabID)
            perfRecorder.event(
                "run.terminal.commitRejected",
                tabID: request.binding.tabID,
                fields: [
                    "reason": reason,
                    "source": request.source,
                    "state": request.terminalState.rawValue
                ]
            )
        #endif
    }
}
