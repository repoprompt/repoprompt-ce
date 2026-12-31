import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
#if canImport(Darwin)
    import Darwin
#endif

@MainActor
extension CodexAgentModeCoordinator {
    func enqueueCodexFallback(
        session: AgentTabSession,
        context: AgentTabSession.CodexFallbackSubmissionContext?,
        text: String,
        attachments: [AgentFileAttachment],
        selection: (model: String?, reasoningEffort: String?, serviceTier: String?),
        autoEffortApplied: Bool,
        attachmentReservationID: UUID?,
        reason: CodexTurnFallbackDecision,
        controller: any CodexSessionControlling,
        stopFence: AgentRunStartStopFence,
        launchFence: AgentProviderLaunchInput.DispatchFence?
    ) -> NativeSendOutcome {
        guard stopFence.permitsStart(of: session) else { return .stale(reason: "Codex queued fallback was invalidated by Stop.") }
        if context?.requiredSteerTurn != nil {
            attachmentRuntime?.finalizeAttachmentsForTurn(
                for: session, reservationID: attachmentReservationID, disposition: .restoreToPending
            )
            return .preDispatchRejected(message: "Codex could not steer the selected turn. Review the draft before resending.")
        }
        guard let threadID = session.codexConversationID,
              let runID = session.runID,
              let runAttemptID = session.activeRunAttemptID
        else {
            return .stale(reason: "Codex could not queue fallback delivery because its run lineage changed.")
        }
        let submission = fallbackSubmissionContext(context, text: text, attachments: attachments, stopFence: stopFence)
        let externalInputFence = submission.externalInputFence ?? launchFence
        guard externalInputFence?.isCurrent() != false else {
            return .stale(reason: "The queued input's originating route changed before admission.")
        }
        if session.codexFallbackQueue.contains(where: { $0.id == submission.queueID })
            || session.codexFallbackDispatchInFlight?.id == submission.queueID
        {
            return .queuedFallback(queueID: submission.queueID, reason: reason)
        }
        if case let .mcp(attemptID) = submission.origin,
           !session.codexSteerAckTracker.canDispatch(attemptID: attemptID)
        {
            return .cancelled
        }
        if var attempt = session.oversight.pendingAutoWake, attempt.isPeriodic,
           attempt.phase == .dispatching
        {
            attempt.phase = .preparingDispatch
            attempt.physicalOutcome = .notAttempted
            attempt.periodicProducerDispatchID = .codexFallback(queueID: submission.queueID)
            session.oversight.pendingAutoWake = attempt
        }
        let entry = AgentTabSession.CodexFallbackQueueEntry(
            id: submission.queueID,
            providerText: submission.providerText,
            attachments: submission.attachments,
            taggedFileAttachments: submission.taggedFileAttachments,
            model: selection.model,
            reasoningEffort: selection.reasoningEffort,
            serviceTier: selection.serviceTier,
            autoEffortApplied: autoEffortApplied,
            attachmentReservationID: attachmentReservationID,
            optimisticUserItemID: submission.optimisticUserItemID,
            draftText: submission.draftText,
            origin: submission.origin,
            fallbackReason: reason,
            originThreadID: threadID,
            originControllerInstanceID: ObjectIdentifier(controller),
            originControllerGeneration: session.codexControllerGeneration,
            originRunID: runID,
            originRunAttemptID: runAttemptID,
            blockingTurn: recoverableCodexFallbackBlockingTurn(session: session),
            state: .queued,
            monitoringDispatchContext: AgentSessionLinkDispatchContext(session: session, dispatchID: .codexFallback(queueID: submission.queueID)),
            stopFence: submission.stopFence ?? stopFence,
            externalInputFence: externalInputFence
        )
        detachCodexFallbackAttachmentReservation(attachmentReservationID, session: session)
        session.codexFallbackQueue.append(entry)
        if let auditTurnID = submission.optimisticUserItemID {
            session.updateAutomationAudit(turnID: auditTurnID) { $0.recordCodexQueuedFallback() }
        }
        if case let .mcp(attemptID) = submission.origin {
            session.codexSteerAckTracker.resolve(
                attemptID: attemptID,
                state: .durablyQueued(queueID: submission.queueID)
            )
        } else if session.mcpControlContext != nil {
            Task { @MainActor [mcpRuntime, weak session] in
                guard let session else { return }
                await mcpRuntime?.signalMCPInstructionDelivered(for: session)
            }
        }
        session.isDirty = true
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
        persistenceRuntime?.scheduleSave(for: session)
        if case .noActiveTurn = reason {
            scheduleCodexFallbackIdlePump(session: session, queueID: submission.queueID)
        }
        return .queuedFallback(queueID: submission.queueID, reason: reason)
    }

    private func scheduleCodexFallbackIdlePump(
        session: AgentTabSession,
        queueID: UUID
    ) {
        guard session.codexFallbackPumpTask == nil else { return }
        session.codexFallbackPumpTask = Task { @MainActor [weak self, weak session] in
            defer { session?.codexFallbackPumpTask = nil }
            guard let self, let session else { return }
            await pumpCodexFallbackIfAuthoritativelyIdle(session: session, queueID: queueID)
        }
    }

    private static let maxCodexFallbackIdlePumpAttempts = 60
    private static let maxCodexFallbackSuccessorRetryAttempts = 30

    private func pumpCodexFallbackIfAuthoritativelyIdle(
        session: AgentTabSession,
        queueID: UUID
    ) async {
        var retryDelayNanos: UInt64 = 100_000_000
        var attempts = 0
        while !Task.isCancelled {
            guard session.codexFallbackDispatchInFlight == nil,
                  // An accepted owner turn owns the queue until its lifecycle resolves, and
                  // resolving it releases or abandons these entries through the lifecycle
                  // paths. Polling the thread in the meantime can only reach a wrong answer.
                  session.codexFallbackHookGateOwnerBlocker == nil,
                  let head = session.codexFallbackQueue.first,
                  head.id == queueID,
                  head.state == .queued,
                  case .noActiveTurn = head.fallbackReason,
                  let controller = session.codexController,
                  ObjectIdentifier(controller) == head.originControllerInstanceID,
                  session.codexControllerGeneration == head.originControllerGeneration,
                  session.codexConversationID == head.originThreadID,
                  session.runID == head.originRunID,
                  session.activeRunAttemptID == head.originRunAttemptID
            else { return }
            guard attempts < Self.maxCodexFallbackIdlePumpAttempts else {
                abandonCodexFallbackQueue(
                    session: session,
                    reason: "Codex queued follow-up timed out waiting for the thread to become idle."
                )
                return
            }
            attempts += 1
            let observedBlockingTurn = head.blockingTurn
            let observedHookGateGeneration = session.codexHookGateGeneration
            do {
                let snapshot = try await controller.readThreadSnapshot(includeTurns: true, timeout: 2)
                guard !Task.isCancelled else { return }
                // Reading the snapshot suspends, so the answer only describes a queue that is
                // still exactly as it was when the read was issued. A blocker installed or
                // rebound in that window refers to a turn the read never saw, and an owner
                // turn that has been accepted may not have reached the thread yet — neither
                // can be retired by this answer, so both send the pump back around.
                if snapshot.conversationID == head.originThreadID,
                   snapshot.runtimeStatus == .idle,
                   snapshot.currentTurnID == nil,
                   snapshot.activeTurnIDs.isEmpty,
                   session.codexFallbackDispatchInFlight == nil,
                   session.codexFallbackHookGateOwnerBlocker == nil,
                   session.codexHookGateGeneration == observedHookGateGeneration,
                   let currentHead = session.codexFallbackQueue.first,
                   currentHead.id == queueID,
                   currentHead.state == .queued,
                   currentHead.blockingTurn == observedBlockingTurn
                {
                    if let observedBlockingTurn,
                       session.codexAuthoritativeActiveTurn?.turnID == observedBlockingTurn.turnID
                    {
                        session.codexAuthoritativeActiveTurn = nil
                    }
                    session.codexAnonymousActiveTurn = nil
                    // Dropping the proven-finished blocker is what lets the claim path — which
                    // refuses a still-blocked head — take the head, and clearing by value keeps
                    // the rest of the queue on one shared blocker so the head's own lifecycle
                    // start rebinds them onto the turn it opens.
                    clearCodexFallbackBlockers(matching: observedBlockingTurn, session: session)
                    _ = await dispatchCodexFallbackHead(
                        session: session,
                        expectedQueueID: queueID,
                        beginsSuccessorAttempt: false
                    )
                    return
                }
            } catch {
                // Snapshot failures are transient; keep one bounded-backoff pump for this head.
            }
            try? await Task.sleep(nanoseconds: retryDelayNanos)
            retryDelayNanos = min(retryDelayNanos * 2, 1_000_000_000)
        }
    }

    private func activateCodexFallbackAttachmentReservation(
        _ entry: AgentTabSession.CodexFallbackQueueEntry,
        session: AgentTabSession
    ) -> Bool {
        guard !entry.attachments.isEmpty else { return true }
        guard let reservationID = entry.attachmentReservationID else { return false }
        // The idle pump can prove the old turn ended before its terminal event arrives.
        // Finish only consumed files. A live, unwritten reservation still blocks activation.
        if case let .consumed(previousID, _) = session.attachmentTurnState,
           case .noActiveTurn = entry.fallbackReason, session.codexAuthoritativeActiveTurn == nil
        {
            attachmentRuntime?.finalizeAttachmentsForTurn(for: session, reservationID: previousID, disposition: .deleteFiles)
        }
        guard case .idle = session.attachmentTurnState, let attachmentRuntime else { return false }
        attachmentRuntime.reserveAttachmentsForTurn(entry.attachments, session: session, reservationID: reservationID)
        return true
    }

    private func claimCodexFallbackHead(
        session: AgentTabSession,
        expectedQueueID: UUID,
        beginsSuccessorAttempt: Bool
    ) -> AgentTabSession.CodexFallbackQueueEntry? {
        guard session.codexFallbackDispatchInFlight == nil,
              var head = session.codexFallbackQueue.first,
              head.id == expectedQueueID,
              let controller = session.codexController,
              ObjectIdentifier(controller) == head.originControllerInstanceID,
              session.codexControllerGeneration == head.originControllerGeneration,
              session.codexConversationID == head.originThreadID,
              session.runID == head.originRunID,
              head.externalInputFence?.isCurrent() != false,
              head.stopFence?.permitsStart(of: session) ?? true
        else { return nil }
        if beginsSuccessorAttempt {
            guard !session.runState.isActive else { return nil }
        } else {
            guard session.activeRunAttemptID == head.originRunAttemptID else { return nil }
            // A bound entry is releasable only through the successor path, which claims it
            // against the completion of the exact turn it is bound to. Claiming it here would
            // start a second turn while that turn is still running.
            guard head.blockingTurn == nil else { return nil }
        }
        guard activateCodexFallbackAttachmentReservation(head, session: session) else { return nil }
        if beginsSuccessorAttempt {
            _ = session.beginRunAttempt(source: "codex.fallback.successor")
        }
        _ = session.codexFallbackQueue.removeFirst()
        head.state = .dispatching
        session.codexFallbackDispatchInFlight = head
        session.runState = .running
        if beginsSuccessorAttempt {
            session.mcpFollowUpRunPending = false
        }
        presentationRuntime.setAgentRunActive(session, isActive: true)
        mcpRuntime?.handleObservedMCPStateChange(for: session)
        beginTrackedCodexUserTurn(session)
        let dispatchStartedAt = Date()
        session.codexLastEventAt = dispatchStartedAt
        recordCodexWatchdogProgress(for: session, at: dispatchStartedAt)
        updateCodexStallWatchdogState(for: session)
        setRunningStatus("Sending queued message…", source: .transport, session: session, urgent: true)
        return head
    }

    private func discardStaleExternalFallbackHead(
        _ head: AgentTabSession.CodexFallbackQueueEntry, session: AgentTabSession
    ) -> Bool {
        guard head.externalInputFence?.isCurrent() == false,
              session.codexFallbackQueue.first?.id == head.id else { return false }
        // Drop only the exact stale producer, before hook review or run ownership changes.
        // A previous queued receipt remains true and does not promise eventual dispatch.
        _ = session.codexFallbackQueue.removeFirst()
        return true
    }

    private func firstUsableCodexFallback(
        session: AgentTabSession,
        blockedBy blocker: AgentTabSession.CodexFallbackBlockingTurn?
    ) -> AgentTabSession.CodexFallbackQueueEntry? {
        // Advance only over stale external entries waiting on the same proven boundary.
        // Never let losing one external admission strand a valid local queued instruction.
        while let head = session.codexFallbackQueue.first,
              head.state == .queued, head.blockingTurn == blocker
        {
            if !discardStaleExternalFallbackHead(head, session: session) { return head }
        }
        return nil
    }

    @discardableResult
    func dispatchCodexFallbackHead(
        session: AgentTabSession,
        expectedQueueID: UUID,
        beginsSuccessorAttempt: Bool
    ) async -> Bool {
        guard session.codexFallbackQueue.first?.id == expectedQueueID,
              let queuedHead = firstUsableCodexFallback(session: session, blockedBy: nil),
              let controller = session.codexController,
              ObjectIdentifier(controller) == queuedHead.originControllerInstanceID
        else {
            return false
        }
        let hookGateDispatchOwnerToken: UUID?
        do {
            hookGateDispatchOwnerToken = try await gateFirstTurnForProjectHooks(
                session: session,
                controller: controller
            )
        } catch {
            return false
        }
        var dispatched = false
        defer {
            if let hookGateDispatchOwnerToken {
                session.finishCodexHookGateOwnerDispatch(
                    token: hookGateDispatchOwnerToken,
                    succeeded: dispatched
                )
            }
        }
        guard session.codexFallbackQueue.first?.id == queuedHead.id,
              let ready = firstUsableCodexFallback(session: session, blockedBy: nil),
              let head = claimCodexFallbackHead(
                  session: session, expectedQueueID: ready.id, beginsSuccessorAttempt: beginsSuccessorAttempt
              )
        else {
            return false
        }
        dispatched = await dispatchClaimedCodexFallback(head, session: session)
        return true
    }

    @discardableResult
    private func dispatchClaimedCodexFallback(
        _ initialHead: AgentTabSession.CodexFallbackQueueEntry,
        session: AgentTabSession
    ) async -> Bool {
        var head = initialHead
        guard session.codexFallbackDispatchInFlight?.id == head.id else { return false }
        // A published successor claims first and schedules a separate task. Recheck
        // before installing tool tracking or qualifying a provider route for that task.
        if head.externalInputFence?.isCurrent() == false {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                for: session,
                dispatchID: .codexFallback(queueID: head.id)
            )
            await failCodexFallbackDispatch(session: session, entry: head, message: nil)
            return false
        }
        guard var controller = session.codexController,
              ObjectIdentifier(controller) == head.originControllerInstanceID
        else {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                for: session,
                dispatchID: .codexFallback(queueID: head.id)
            )
            await failCodexFallbackDispatch(
                session: session,
                entry: head,
                message: "Codex queued follow-up lost its controller before dispatch."
            )
            return false
        }
        // The queue stored undecorated provider text. Compose here, immediately before the physical
        // fallback dispatch, so an entry that sat in the queue while the user added or removed an oversight link
        // ships the current membership revision rather than the one that was live at enqueue time.
        let promptDispatchID = AgentSessionLinkPromptDispatchID.codexFallback(queueID: head.id)
        let dispatchAttemptID = session.activeRunAttemptID
        let dispatchBinding = session.persistentSessionBindingIdentity
        let dispatchBindingGeneration = session.bindingTransitionGeneration
        var reconnectLaunchInput: AgentProviderLaunchInput?
        var reconnectHookGateToken: UUID?
        var reconnectDispatchAccepted = false
        defer {
            if let reconnectHookGateToken {
                session.finishCodexHookGateOwnerDispatch(token: reconnectHookGateToken, succeeded: reconnectDispatchAccepted)
            }
        }
        func ownsFallbackDispatch() -> Bool {
            session.codexFallbackDispatchInFlight?.id == head.id
                && session.activeRunAttemptID == dispatchAttemptID
                && session.persistentSessionBindingIdentity == dispatchBinding
                && session.bindingTransitionGeneration == dispatchBindingGeneration
                && session.runID == head.originRunID
                && session.codexController.map(ObjectIdentifier.init) == head.originControllerInstanceID
                && session.codexControllerGeneration == head.originControllerGeneration
                && session.codexConversationID == head.originThreadID
        }
        if session.codexNeedsReconnect || compactedCodexThread(for: session) != nil || session.codexContextWindowRequiresReconnect(defaults: preferenceDefaults) {
            guard ownsFallbackDispatch() else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: promptDispatchID
                )
                return false
            }
            guard !Task.isCancelled,
                  head.stopFence?.permitsStart(of: session) ?? true
            else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: promptDispatchID
                )
                await failCodexFallbackDispatch(session: session, entry: head, message: nil)
                return false
            }
            do {
                reconnectLaunchInput = try await captureCodexLaunchInput(for: session)
            } catch {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: promptDispatchID)
                if ownsFallbackDispatch() {
                    await failCodexFallbackDispatch(
                        session: session, entry: head,
                        message: error is CancellationError ? nil : "Codex queued follow-up lost its workspace before reconnecting."
                    )
                }
                return false
            }
            guard ownsFallbackDispatch() else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: promptDispatchID)
                return false
            }
            guard !Task.isCancelled, head.stopFence?.permitsStart(of: session) ?? true else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: promptDispatchID)
                await failCodexFallbackDispatch(session: session, entry: head, message: nil)
                return false
            }
            await ensureCodexNativeSession(
                session: session,
                allowMissingRolloutFallback: false,
                preserveFallbackQueueForReconnect: true,
                providerLaunchInput: reconnectLaunchInput
            )
            guard session.codexFallbackDispatchInFlight?.id == head.id,
                  session.activeRunAttemptID == dispatchAttemptID,
                  session.persistentSessionBindingIdentity == dispatchBinding,
                  session.bindingTransitionGeneration == dispatchBindingGeneration
            else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: promptDispatchID
                )
                return false
            }
            guard !Task.isCancelled,
                  head.stopFence?.permitsStart(of: session) ?? true,
                  !session.codexNeedsReconnect,
                  !session.codexContextWindowRequiresReconnect(defaults: preferenceDefaults),
                  compactedCodexThread(for: session) == nil,
                  let reconnectedController = session.codexController,
                  reconnectedController.hasActiveThread,
                  let reconnectedRunID = session.runID,
                  session.codexConversationID == head.originThreadID
            else {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                    for: session,
                    dispatchID: promptDispatchID
                )
                await failCodexFallbackDispatch(
                    session: session,
                    entry: head,
                    message: Task.isCancelled || !(head.stopFence?.permitsStart(of: session) ?? true)
                        ? nil
                        : "Codex queued follow-up could not restore its RepoPrompt MCP session before dispatch."
                )
                return false
            }
            let predecessor = head
            controller = reconnectedController
            head = head.rebindingControllerLineage(
                controllerInstanceID: ObjectIdentifier(reconnectedController),
                controllerGeneration: session.codexControllerGeneration,
                runID: reconnectedRunID
            )
            session.codexFallbackDispatchInFlight = head
            rebindQueuedCodexFallbackEntriesAfterReconnect(session: session, from: predecessor, to: head)
            do {
                // Approval belongs to the controller that is about to execute the first turn.
                reconnectHookGateToken = try await gateFirstTurnForProjectHooks(session: session, controller: controller)
            } catch {
                linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: promptDispatchID)
                if ownsFallbackDispatch() {
                    await failCodexFallbackDispatch(
                        session: session, entry: head,
                        message: error is CancellationError ? nil : "Codex queued follow-up could not finish project hook review."
                    )
                }
                return false
            }
        }
        // A fallback successor bypasses normal session readiness, including its attempt-scoped observer registration.
        await ensureCodexToolTrackingForReadySessionIfNeeded(for: session, runID: head.originRunID)
        let qualification = await linkExecutionRuntime?.qualifyProviderInputRoute(for: session) ?? .unavailable
        let workspaceIsCurrent = await reconnectLaunchInput?.validate(for: session) ?? true
        // Qualification suspends. A replaced run/head/controller may not spend this old entry or
        // terminalize its successor; the queue's exact owner handles its own cancellation.
        guard ownsFallbackDispatch()
        else {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: promptDispatchID)
            return false
        }
        guard !Task.isCancelled,
              head.externalInputFence?.isCurrent() != false,
              head.stopFence?.permitsStart(of: session) ?? true,
              workspaceIsCurrent, reconnectLaunchInput?.isCurrent(for: session) != false,
              qualification.allowsDispatch,
              linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: qualification) == true
        else {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: promptDispatchID)
            await failCodexFallbackDispatch(
                session: session, entry: head,
                message: Task.isCancelled ? nil : "Codex queued follow-up lost its exact RepoPrompt MCP route before dispatch."
            )
            return false
        }
        if let captured = head.monitoringDispatchContext, captured.isPeriodic,
           session.oversight.pendingAutoWake?.wakeID != captured.dispatchID.autoWakeID
        {
            await failCodexFallbackDispatch(session: session, entry: head, message: nil)
            return false
        }
        let monitoring = linkExecutionRuntime?.agentSessionLinkDecoratedProviderText(
            head.providerText,
            session: session,
            dispatchID: promptDispatchID
        )
        let requiredLaneUnavailable = monitoring?.mustAbortDispatch == true
            || (monitoring == nil && AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(session, promptDispatchID))
        guard !requiredLaneUnavailable else {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                for: session,
                dispatchID: promptDispatchID
            )
            await failCodexFallbackDispatch(session: session, entry: head, message: nil)
            return false
        }
        await controller.prepareUserTurnPermissions()
        let inputProof = await linkExecutionRuntime?.agentSessionLinkProveProviderInput(for: session, claim: monitoring?.claim)
        // Managed metadata proof can suspend too, even without local input.
        guard ownsFallbackDispatch()
        else {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: promptDispatchID)
            return false
        }
        guard !Task.isCancelled, head.externalInputFence?.isCurrent() != false,
              head.stopFence?.permitsStart(of: session) ?? true,
              reconnectLaunchInput?.isCurrent(for: session) != false,
              linkExecutionRuntime?.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: qualification) == true
        else {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: promptDispatchID)
            await failCodexFallbackDispatch(
                session: session, entry: head,
                message: Task.isCancelled || !(head.stopFence?.permitsStart(of: session) ?? true)
                    ? nil : "Codex queued follow-up lost its exact RepoPrompt MCP route before dispatch."
            )
            return false
        }
        let acquiredPhysicalDispatch = linkExecutionRuntime?.agentSessionLinkAcquirePhysicalDispatch(
            for: session,
            dispatchID: promptDispatchID
        ) ?? !AgentSessionLinkExecutionRuntime.dispatchRequiresLaneBatch(session, promptDispatchID)
        guard acquiredPhysicalDispatch else {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                for: session,
                dispatchID: promptDispatchID
            )
            await failCodexFallbackDispatch(session: session, entry: head, message: nil)
            return false
        }
        guard session.codexControllerFeatureState?.computerUseEnabled != true else {
            await failCodexFallbackDispatch(session: session, entry: head, message: "Computer Use follow-ups must steer the existing operation, not start another companion turn.")
            return false
        }
        updateCodexStallWatchdogState(for: session)
        if let auditTurnID = head.optimisticUserItemID {
            session.updateAutomationAudit(turnID: auditTurnID) { $0.recordCodexDispatch(.fallbackStart) }
            persistenceRuntime?.scheduleSave(for: session)
        }
        let released = inputProof.flatMap { linkExecutionRuntime?.agentSessionLinkHandoffProviderInput(for: session, dispatchID: promptDispatchID, claim: monitoring?.claim, proof: $0) }
        guard released?.mustAbortDispatch != true, head.externalInputFence?.isCurrent() != false else {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchFailure(
                for: session,
                dispatchID: promptDispatchID
            )
            await failCodexFallbackDispatch(
                session: session, entry: head,
                message: "Codex queued follow-up lost its exact RepoPrompt MCP route before dispatch."
            )
            return false
        }
        do {
            let oracle = session.oracleBackgroundAwareness.reserve(session: session, providerID: ObjectIdentifier(controller))
            defer { session.oracleBackgroundAwareness.release(oracle) }
            let ordinaryText = released?.text(head.providerText) ?? monitoring?.text ?? head.providerText
            var carryingClaim = released == nil ? monitoring?.claim : released?.claim
            try await startCodexHookGateOwnerTurn(ownerToken: reconnectHookGateToken, controller: controller, session: session) {
                try await controller.startUserTurnWithPreparedPermissions(
                    text: oracle?.decorating(ordinaryText) ?? ordinaryText,
                    attachments: head.attachments,
                    model: head.model,
                    reasoningEffort: head.reasoningEffort,
                    serviceTier: head.serviceTier, isolation: #isolation
                ) {
                    guard ownsFallbackDispatch(), !Task.isCancelled, head.externalInputFence?.isCurrent() != false,
                          head.stopFence?.permitsStart(of: session) ?? true, reconnectLaunchInput?.isCurrent(for: session) != false,
                          session.codexControllerFeatureState?.computerUseEnabled != true, let linkExecutionRuntime,
                          linkExecutionRuntime.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: qualification)
                    else { throw CancellationError() }
                    let retry = try AgentSessionProviderInputRuntime.codexStartRetryText(
                        head.providerText, session: session, dispatchID: promptDispatchID, links: linkExecutionRuntime,
                        claim: &carryingClaim, proof: inputProof, disclosedLocalInputs: released?.disclosedLocalInputs == true
                    )
                    return oracle?.decorating(retry) ?? retry
                }
            }
            reconnectDispatchAccepted = true
            session.oracleBackgroundAwareness.accept(oracle)
            // Acceptance is the non-throwing `startUserTurn` return that produces the enclosing `.sent`
            // path; the in-flight bookkeeping below is local state, not provider acceptance.
            if let auditTurnID = head.optimisticUserItemID {
                session.updateAutomationAudit(turnID: auditTurnID) {
                    $0.recordCodexStartAccepted(
                        effortRaw: head.reasoningEffort,
                        autoEffortApplied: head.autoEffortApplied
                    )
                }
                persistenceRuntime?.scheduleSave(for: session)
            }
            linkExecutionRuntime?.acceptAgentSessionLinkDispatch(session: session, context: monitoring?.dispatchContext, claim: carryingClaim)
            guard var inFlight = session.codexFallbackDispatchInFlight,
                  inFlight.id == head.id,
                  session.codexController.map(ObjectIdentifier.init) == head.originControllerInstanceID
            else { return true }
            if case .lifecycleStarted = inFlight.state {
                session.codexFallbackDispatchInFlight = nil
            } else {
                inFlight.state = .awaitingLifecycleStart
                session.codexFallbackDispatchInFlight = inFlight
            }
            await applySuccessfulCodexNativeSend(
                for: session,
                runID: session.runID ?? head.originRunID,
                attachments: head.attachments,
                attachmentReservationID: head.attachmentReservationID
            )
            if let ownership = session.activeRunOwnership {
                session.recordRunProgress(
                    ownership: ownership,
                    kind: .stageTransition,
                    stage: .running
                )
            }
            return true
        } catch {
            // Teardown or a newer run may have taken ownership while turn/start was suspended.
            guard ownsFallbackDispatch() else { return false }
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchFailure(
                for: session,
                dispatchID: promptDispatchID
            )
            await failCodexFallbackDispatch(
                session: session,
                entry: head,
                message: "Codex queued follow-up failed to start: \(error.localizedDescription)",
                restoreUnsentInput: false
            )
            return false
        }
    }

    private func rebindQueuedCodexFallbackEntriesAfterReconnect(
        session: AgentTabSession,
        from predecessor: AgentTabSession.CodexFallbackQueueEntry,
        to successor: AgentTabSession.CodexFallbackQueueEntry
    ) {
        guard !session.codexFallbackQueue.isEmpty else { return }
        session.codexFallbackQueue = session.codexFallbackQueue.map { entry in
            guard entry.originControllerInstanceID == predecessor.originControllerInstanceID,
                  entry.originControllerGeneration == predecessor.originControllerGeneration,
                  entry.originRunID == predecessor.originRunID,
                  entry.originThreadID == predecessor.originThreadID
            else {
                return entry
            }
            return entry.rebindingControllerLineage(
                controllerInstanceID: successor.originControllerInstanceID,
                controllerGeneration: successor.originControllerGeneration,
                runID: successor.originRunID
            )
        }
    }

    private func failCodexFallbackDispatch(
        session: AgentTabSession,
        entry: AgentTabSession.CodexFallbackQueueEntry,
        message: String?,
        restoreUnsentInput: Bool = true
    ) async {
        if session.codexFallbackQueue.first?.id == entry.id {
            session.codexFallbackQueue.removeFirst()
        }
        if session.codexFallbackDispatchInFlight?.id == entry.id {
            session.codexFallbackDispatchInFlight = nil
        }
        session.mcpFollowUpRunPending = false
        session.codexPendingTurnKind = nil
        // A transport error can arrive after the provider read this exact upload.
        if let reservationID = entry.attachmentReservationID {
            attachmentRuntime?.finalizeAttachmentsForTurn(
                for: session,
                reservationID: reservationID,
                disposition: restoreUnsentInput ? .restoreToPending : .keepFiles
            )
        }
        if restoreUnsentInput {
            withdrawQueuedInput(entry, from: session, failedBeforeWrite: true)
            let pendingTaggedIDs = Set(session.pendingTaggedFileAttachments.map(\.id))
            session.pendingTaggedFileAttachments.append(contentsOf: entry.taggedFileAttachments.filter {
                !pendingTaggedIDs.contains($0.id)
            })
            if case .manual = entry.origin,
               !entry.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                draftRecovery?.restoreDraftText(
                    session,
                    entry.draftText,
                    message ?? "Codex queued follow-up could not start.",
                    .prependAlways
                )
            }
        }
        if let message {
            session.appendItem(.error(message, sequenceIndex: session.nextSequenceIndex))
        }
        let failedBinding = session.persistentSessionBindingIdentity
        let queuedSuccessorID = session.codexFallbackQueue.first?.id
        if session.activeRunOwnership != nil {
            await finalizeCodexRun(
                session,
                turnStatus: .failed,
                reason: "fallback-dispatch-failed",
                errorMessage: nil,
                notifyOnCompleted: false
            )
        } else {
            session.runState = .failed
            presentationRuntime.setAgentRunActive(session, isActive: false)
        }
        guard session.persistentSessionBindingIdentity == failedBinding else { return }
        if let queuedSuccessorID, session.codexFallbackQueue.first?.id == queuedSuccessorID {
            abandonCodexFallbackQueue(
                session: session,
                reason: "Codex queued follow-ups were cancelled after an earlier queued dispatch failed."
            )
        }
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
        persistenceRuntime?.scheduleSave(for: session)
    }

    enum CodexFallbackAbandonmentMode: Equatable {
        case restoreInput
        case discardInput
    }

    private func withdrawQueuedInput(
        _ entry: AgentTabSession.CodexFallbackQueueEntry,
        from session: AgentTabSession,
        failedBeforeWrite: Bool = false
    ) {
        guard let id = entry.optimisticUserItemID,
              let index = session.items.firstIndex(where: { $0.id == id }) else { return }
        // Handoff context can augment the queued payload after the optimistic row was published.
        let item = session.items[index]
        guard item.kind == .user, item.userInputOrigin == nil,
              !session.items.dropFirst(index + 1).contains(where: { $0.id == id }),
              item.crossSessionAttribution == nil || item.externalInputMetadata == nil,
              !session.automationTurnAudit.contains(where: {
                  // Route validation can still reject the turn after recording fallbackStart.
                  $0.turnID == id && ($0.providerTurnAccepted || (!failedBeforeWrite && $0.codexDelivery == .fallbackStart))
              })
        else { return }

        // Retire the exact request before removal can trigger a refresh. Otherwise the
        // positional merge can fill its slot with the next request and retain that request twice.
        let turns = session.transcript.turns
        if let slot = turns.firstIndex(where: { $0.request?.id == id }) {
            guard turns[slot].retentionTier == .full, turns[slot].request == AgentTranscriptRequestAnchor(from: item),
                  !turns.dropFirst(slot + 1).contains(where: { $0.request?.id == id }) else { return }
            if slot == turns.firstIndex(where: { $0.retentionTier == .full }),
               let reply = leadingResponse(in: session, excluding: id)
            {
                // Exposing a reply creates a requestless turn before the next request.
                session.transcript.turns[slot] = .init(id: reply.id, startedAt: reply.timestamp)
            } else {
                session.transcript.turns.remove(at: slot)
            }
        }
        _ = session.removeItem(at: index)
    }

    private func leadingResponse(in session: AgentTabSession, excluding id: UUID) -> AgentChatItem? {
        let policy = AgentTranscriptImportPolicy.liveSession(hidePendingQuestionToolCall: session.hasPendingQuestionUI)
        let first = session.items.lazy.filter {
            $0.id != id && AgentTranscriptIO.shouldIncludeLegacyItem($0, policy: policy)
        }.min { ($0.sequenceIndex, $0.timestamp) < ($1.sequenceIndex, $1.timestamp) }
        return first?.kind == .user ? nil : first
    }

    func abandonCodexFallbackQueue(
        session: AgentTabSession,
        reason: String,
        mode: CodexFallbackAbandonmentMode = .restoreInput
    ) {
        session.codexFallbackPumpTask?.cancel()
        session.codexFallbackPumpTask = nil
        session.codexFallbackSuccessorRetryTask?.cancel()
        session.codexFallbackSuccessorRetryTask = nil
        session.codexFallbackSuccessorDispatchTask?.cancel()
        session.codexFallbackSuccessorDispatchTask = nil
        session.mcpFollowUpRunPending = false
        session.codexFallbackHookGateOwnerBlocker = nil
        // Capture the original producer before teardown; settlement may admit a successor.
        let abandonedWake = session.oversight.pendingAutoWake.flatMap { attempt -> (UUID, AgentSessionLinkPromptDispatchID)? in
            let entry = session.codexFallbackQueue.first(where: { $0.monitoringDispatchContext?.dispatchID.autoWakeID == attempt.wakeID })
                ?? session.codexFallbackDispatchInFlight.flatMap { $0.monitoringDispatchContext?.dispatchID.autoWakeID == attempt.wakeID ? $0 : nil }
            guard let entry else { return nil }
            return (attempt.wakeID, attempt.isPeriodic ? .codexFallback(queueID: entry.id) : .autoWake(wakeID: attempt.wakeID))
        }
        let queued = session.codexFallbackQueue
        session.codexFallbackQueue.removeAll()
        for entry in queued {
            if case let .mcp(attemptID) = entry.origin {
                session.codexSteerAckTracker.markStale(attemptID: attemptID, reason: reason)
            }
            withdrawQueuedInput(entry, from: session)
            if mode == .restoreInput {
                let pendingAttachmentIDs = Set(session.pendingFileAttachments.map(\.id))
                session.pendingFileAttachments.append(contentsOf: entry.attachments.filter {
                    !pendingAttachmentIDs.contains($0.id)
                })
                let pendingTaggedIDs = Set(session.pendingTaggedFileAttachments.map(\.id))
                session.pendingTaggedFileAttachments.append(contentsOf: entry.taggedFileAttachments.filter {
                    !pendingTaggedIDs.contains($0.id)
                })
                if case .manual = entry.origin,
                   !entry.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    draftRecovery?.restoreDraftText(session, entry.draftText, reason, .prependAlways)
                }
            }
        }
        if let inFlight = session.codexFallbackDispatchInFlight {
            if case let .mcp(attemptID) = inFlight.origin {
                session.codexSteerAckTracker.markStale(attemptID: attemptID, reason: reason)
            }
            attachmentRuntime?.finalizeAttachmentsForTurn(
                for: session,
                reservationID: inFlight.attachmentReservationID,
                disposition: .keepFiles
            )
            session.codexFallbackDispatchInFlight = nil
            if mode == .restoreInput {
                session.appendItem(.error(reason, sequenceIndex: session.nextSequenceIndex))
            }
        }
        if let (wakeID, dispatchID) = abandonedWake, session.oversight.pendingAutoWake?.wakeID == wakeID {
            linkExecutionRuntime?.agentSessionLinkRecordPhysicalDispatchNotAttempted(
                for: session,
                dispatchID: dispatchID
            )
        }
        mcpRuntime?.handleObservedMCPStateChange(for: session)
        presentationRuntime.requestUIRefresh(for: session, urgent: true)
        persistenceRuntime?.scheduleSave(for: session)
    }

    func handleMCPControlReset(
        for session: AgentTabSession,
        reason: String
    ) {
        guard session.codexFallbackSuccessorRetryTask != nil
            || !session.codexFallbackQueue.isEmpty
            || session.codexFallbackDispatchInFlight != nil
        else {
            return
        }
        abandonCodexFallbackQueue(session: session, reason: reason)
    }

    /// Retargets every queued entry currently waiting on `previousBlockingTurn`. Only
    /// `.queued` entries participate: a claimed entry's blocker describes a dispatch already
    /// under way, which each caller resolves on its own terms.
    private func retargetQueuedCodexFallbackBlockers(
        from previousBlockingTurn: AgentTabSession.CodexFallbackBlockingTurn?,
        to blockingTurn: AgentTabSession.CodexFallbackBlockingTurn?,
        session: AgentTabSession
    ) {
        for index in session.codexFallbackQueue.indices {
            guard session.codexFallbackQueue[index].state == .queued,
                  session.codexFallbackQueue[index].blockingTurn == previousBlockingTurn
            else { continue }
            session.codexFallbackQueue[index].blockingTurn = blockingTurn
        }
    }

    /// Releases entries whose blocking turn is proven finished. An in-flight dispatch is
    /// deliberately left alone: it is already past the claim and owns its own completion.
    private func clearCodexFallbackBlockers(
        matching blockingTurn: AgentTabSession.CodexFallbackBlockingTurn?,
        session: AgentTabSession
    ) {
        guard blockingTurn != nil else { return }
        retargetQueuedCodexFallbackBlockers(
            from: blockingTurn,
            to: nil,
            session: session
        )
    }

    /// Moves the queue onto a different blocking turn, in-flight dispatch included: a rebind
    /// means the turn everything was waiting on has been superseded rather than finished, and
    /// the in-flight entry is the one whose lifecycle carries the queue forward.
    func rebindCodexFallbackBlockers(
        from previousBlockingTurn: AgentTabSession.CodexFallbackBlockingTurn?,
        to blockingTurn: AgentTabSession.CodexFallbackBlockingTurn,
        session: AgentTabSession
    ) {
        if var inFlight = session.codexFallbackDispatchInFlight,
           inFlight.blockingTurn == previousBlockingTurn
        {
            inFlight.blockingTurn = blockingTurn
            session.codexFallbackDispatchInFlight = inFlight
        }
        retargetQueuedCodexFallbackBlockers(
            from: previousBlockingTurn,
            to: blockingTurn,
            session: session
        )
    }

    /// The gate ownership and run lineage a first-turn dispatch held when it issued
    /// `turn/start`. Captured before the call because the call can outlive all of it:
    /// cancellation or controller replacement can hand the session to a different
    /// controller, run attempt, and gate owner while the request is still in flight.
    private struct CodexHookGateOwnerDispatchScope {
        let ownerToken: UUID
        let controllerInstanceID: ObjectIdentifier
        let controllerGeneration: UUID
        let threadID: String
        let runID: UUID?
        let runAttemptID: UUID
    }

    private func codexHookGateOwnerDispatchScope(
        ownerToken: UUID?,
        controller: any CodexSessionControlling,
        session: AgentTabSession
    ) -> CodexHookGateOwnerDispatchScope? {
        guard let ownerToken,
              let threadID = session.codexConversationID,
              let runAttemptID = session.activeRunAttemptID
        else { return nil }
        return .init(
            ownerToken: ownerToken,
            controllerInstanceID: ObjectIdentifier(controller),
            controllerGeneration: session.codexControllerGeneration,
            threadID: threadID,
            runID: session.runID,
            runAttemptID: runAttemptID
        )
    }

    /// Issues a hook-gate owner's first `turn/start` and binds the coalesced queue to the
    /// turn it accepts. The scope is captured before the call rather than after, because the
    /// call can outlive the gate ownership and run lineage it was issued under.
    @discardableResult
    func startCodexHookGateOwnerTurn(
        ownerToken: UUID?,
        controller: any CodexSessionControlling,
        session: AgentTabSession,
        start: () async throws -> CodexTurnStartReceipt
    ) async throws -> CodexTurnStartReceipt {
        let scope = codexHookGateOwnerDispatchScope(
            ownerToken: ownerToken,
            controller: controller,
            session: session
        )
        let receipt = try await start()
        bindQueuedCodexFallbacksToAcceptedHookGateTurn(
            scope: scope,
            submissionID: receipt.provisionalSubmissionID,
            session: session
        )
        return receipt
    }

    /// Binds queued follow-ups to the turn a hook-gate owner has just had accepted.
    ///
    /// Releasing the gate resumes every coalesced waiter at once, and a resumed waiter's
    /// claim path validates run lineage only, so without a blocker it would start a second
    /// turn while this one is still running. The accepted `turn/start` receipt is the only
    /// identifier for the new turn available synchronously here — the authoritative identity
    /// arrives later on an independent event stream — so binding cannot wait for it.
    ///
    /// Every field of the blocker comes from the captured scope, and the scope must still be
    /// the session's current gate owner and lineage: a return that lost either would otherwise
    /// stamp a superseded turn's submission ID onto whatever controller and run now hold the
    /// session, and the gate would reject that same token moments later.
    private func bindQueuedCodexFallbacksToAcceptedHookGateTurn(
        scope: CodexHookGateOwnerDispatchScope?,
        submissionID: String,
        session: AgentTabSession
    ) {
        guard let scope,
              session.codexHookGateDispatchOwnerToken == scope.ownerToken,
              let controller = session.codexController,
              ObjectIdentifier(controller) == scope.controllerInstanceID,
              session.codexControllerGeneration == scope.controllerGeneration,
              session.codexConversationID == scope.threadID,
              session.runID == scope.runID,
              session.activeRunAttemptID == scope.runAttemptID,
              session.codexFallbackDispatchInFlight == nil,
              session.codexFallbackHookGateOwnerBlocker == nil,
              session.codexFallbackQueue.contains(where: {
                  $0.state == .queued && $0.blockingTurn == nil
              })
        else { return }
        let blockingTurn = AgentTabSession.CodexFallbackBlockingTurn(
            threadID: scope.threadID,
            turnID: submissionID,
            controllerInstanceID: scope.controllerInstanceID,
            controllerGeneration: scope.controllerGeneration,
            runID: scope.runID,
            runAttemptID: scope.runAttemptID
        )
        session.codexFallbackHookGateOwnerBlocker = blockingTurn
        rebindCodexFallbackBlockers(from: nil, to: blockingTurn, session: session)
    }

    /// Binds queued follow-ups when a hook-gate owner's turn announces its lifecycle start
    /// before its `turn/start` call returns — the receipt and the event stream are
    /// independent, so either can arrive first. The gate is still held, so no waiter has
    /// resumed and the queue is still bindable. Waiting for the receipt instead would risk
    /// this turn ending first, leaving the completion with no blocker to release.
    private func bindQueuedCodexFallbacksToStartedHookGateOwnerTurn(
        _ identity: AgentTabSession.CodexAuthoritativeTurnIdentity,
        session: AgentTabSession
    ) {
        guard session.codexHookGateDispatchOwnerToken != nil,
              session.codexFallbackHookGateOwnerBlocker == nil,
              session.codexFallbackDispatchInFlight == nil,
              identity.threadID == session.codexConversationID,
              identity.runID == session.runID,
              identity.runAttemptID == session.activeRunAttemptID,
              session.codexFallbackQueue.contains(where: {
                  $0.state == .queued && $0.blockingTurn == nil
              })
        else { return }
        let blockingTurn = codexFallbackBlockingTurn(for: identity)
        session.codexFallbackHookGateOwnerBlocker = blockingTurn
        rebindCodexFallbackBlockers(from: nil, to: blockingTurn, session: session)
    }

    /// Resolves follow-ups belonging to an owner turn that ended without ever becoming
    /// identifiable — a nil-ID lifecycle, or a run terminalized with no correlated
    /// completion. Successor release matches an exact identity and a terminal run only hands
    /// work on through that path, so such a turn can never release its queue.
    ///
    /// Both shapes of ownership are resolved here, because the receipt and the lifecycle race
    /// each other. An owner that has already had its turn accepted is found through the
    /// receipt-derived blocker; one still inside `turn/start` has no blocker to match yet, and
    /// is found through the gate it still holds — its coalesced follow-ups are exactly the
    /// unblocked entries that gate is holding back. Missing the second shape would leave those
    /// entries with no owner to wait on and a run lineage they can no longer claim under.
    func reconcileCodexFallbackQueueForUnidentifiedOwnerTerminal(
        session: AgentTabSession,
        reason: String
    ) {
        let pending = session.codexFallbackHookGateOwnerBlocker
        session.codexFallbackHookGateOwnerBlocker = nil
        let boundToAcceptedOwnerTurn = pending.map { blockingTurn in
            session.codexFallbackQueue.contains { $0.blockingTurn == blockingTurn }
                || session.codexFallbackDispatchInFlight?.blockingTurn == blockingTurn
        } ?? false
        let coalescedBehindUnacceptedOwnerTurn = session.codexHookGateDispatchOwnerToken != nil
            && session.codexFallbackQueue.contains { $0.state == .queued && $0.blockingTurn == nil }
        guard boundToAcceptedOwnerTurn || coalescedBehindUnacceptedOwnerTurn else { return }
        abandonCodexFallbackQueue(session: session, reason: reason)
    }

    /// Promotes a receipt-derived blocker to the authoritative blocker for the same turn.
    /// Successor release matches blockers by exact equality, so an entry left holding the
    /// receipt-derived value would never be handed to the turn it is waiting on.
    func upgradeCodexFallbackHookGateOwnerBlocker(
        to identity: AgentTabSession.CodexAuthoritativeTurnIdentity,
        session: AgentTabSession
    ) {
        guard let pending = session.codexFallbackHookGateOwnerBlocker,
              identity.threadID == pending.threadID,
              identity.controllerInstanceID == pending.controllerInstanceID,
              identity.controllerGeneration == pending.controllerGeneration,
              identity.runID == pending.runID,
              identity.runAttemptID == pending.runAttemptID
        else { return }
        session.codexFallbackHookGateOwnerBlocker = nil
        let blockingTurn = codexFallbackBlockingTurn(for: identity)
        guard blockingTurn != pending else { return }
        rebindCodexFallbackBlockers(from: pending, to: blockingTurn, session: session)
    }

    func bindCodexFallbackQueueToStartedTurn(
        _ identity: AgentTabSession.CodexAuthoritativeTurnIdentity,
        session: AgentTabSession
    ) {
        upgradeCodexFallbackHookGateOwnerBlocker(to: identity, session: session)
        bindQueuedCodexFallbacksToStartedHookGateOwnerTurn(identity, session: session)
        guard var inFlight = session.codexFallbackDispatchInFlight else { return }
        // Successor dispatches begin a new run attempt, so lineage deliberately
        // excludes runAttemptID.
        guard identity.threadID == inFlight.originThreadID,
              identity.controllerInstanceID == inFlight.originControllerInstanceID,
              identity.controllerGeneration == inFlight.originControllerGeneration,
              identity.runID == inFlight.originRunID
        else { return }
        let previousBlockingTurn = inFlight.blockingTurn
        let blockingTurn = codexFallbackBlockingTurn(for: identity)
        switch inFlight.state {
        case .awaitingLifecycleStart:
            session.codexFallbackDispatchInFlight = nil
        case .dispatching:
            inFlight.state = .lifecycleStarted
            session.codexFallbackDispatchInFlight = inFlight
        case .lifecycleStarted:
            return
        case .queued, .eligibleForSuccessor:
            return
        }
        rebindCodexFallbackBlockers(
            from: previousBlockingTurn,
            to: blockingTurn,
            session: session
        )
    }

    /// A completed turn can be waiting for its own start receipt. Only that event may
    /// settle the run if the receipt is lost. Other hook waiters still fail closed.
    @MainActor
    final class EarlyCompletion {
        let owner: UUID
        let turn: AgentTabSession.CodexAuthoritativeTurnIdentity
        let head: AgentTabSession.CodexFallbackQueueEntry
        var sender: CheckedContinuation<Void, Never>?

        init(owner: UUID, turn: AgentTabSession.CodexAuthoritativeTurnIdentity, head: AgentTabSession.CodexFallbackQueueEntry) {
            self.owner = owner
            self.turn = turn
            self.head = head
        }
    }

    func codexFallbackSuccessorForCompletion(
        turnID: String?,
        status: CodexNativeSessionController.TurnStatus,
        completedIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity?,
        earlyCompletion: inout EarlyCompletion?,
        session: AgentTabSession
    ) async -> AgentRunTerminalCommitBarrier.ProviderSuccessor? {
        guard status == .completed,
              let turnID,
              let completedIdentity,
              completedIdentity.turnID == turnID,
              let controller = session.codexController
        else { return nil }
        let blocker = codexFallbackBlockingTurn(for: completedIdentity)
        guard let queuedHead = firstUsableCodexFallback(session: session, blockedBy: blocker),
              ObjectIdentifier(controller) == queuedHead.originControllerInstanceID else { return nil }
        let origin = session.codexHookGateOrigin
        let generation = session.codexHookGateGeneration
        let binding = session.codexHookGateActiveBinding
        if let owner = session.codexHookGateDispatchOwnerToken, earlyCompletionsByDispatchOwner[owner] == nil,
           completedIdentity.turnKind == .user, queuedHead.origin.isMCP,
           let binding, session.codexHookGateBindingMemo == binding
        {
            // The exact lifecycle event owns this blocker even if an older idle read returns first.
            session.codexFallbackPumpTask?.cancel()
            earlyCompletion = EarlyCompletion(owner: owner, turn: completedIdentity, head: queuedHead)
            earlyCompletionsByDispatchOwner[owner] = earlyCompletion
        }
        let hookGateDispatchOwnerToken: UUID?
        do {
            hookGateDispatchOwnerToken = try await gateFirstTurnForProjectHooks(
                session: session,
                controller: controller
            )
        } catch is CancellationError {
            guard earlyCompletion?.sender != nil, !Task.isCancelled, !session.hasActiveCodexHookGateOperation,
                  session.codexHookGateGeneration == generation, session.codexHookGateBindingMemo == binding,
                  session.codexAuthoritativeActiveTurn == nil, session.codexAnonymousActiveTurn == nil,
                  let origin, let command = try? interactions?.codexHookCommand(for: session), command.identity == origin.writer,
                  authoritativeCodexTurnIsCurrent(completedIdentity, session: session),
                  session.codexFallbackQueue.first == queuedHead,
                  queuedHead.stopFence?.permitsStart(of: session) != false
            else { return nil }
            hookGateDispatchOwnerToken = nil
        } catch {
            return nil
        }
        var claimedSuccessor = false
        defer {
            if let hookGateDispatchOwnerToken {
                session.finishCodexHookGateOwnerDispatch(
                    token: hookGateDispatchOwnerToken,
                    succeeded: claimedSuccessor
                )
            }
        }
        guard session.codexFallbackQueue.first?.id == queuedHead.id,
              var head = firstUsableCodexFallback(session: session, blockedBy: blocker),
              session.codexController.map(ObjectIdentifier.init) == head.originControllerInstanceID,
              session.codexControllerGeneration == head.originControllerGeneration
        else { return nil }
        head.state = .eligibleForSuccessor(completedTurnID: turnID)
        session.codexFallbackQueue[0] = head
        claimedSuccessor = true
        return .init(
            id: head.id,
            transitionKind: .relatedFollowUp,
            consumeAfterPublication: { [weak self, weak session] revision, publicationResult in
                guard let self, let session,
                      revision.providerSuccessorID == head.id
                else { return false }
                switch publicationResult {
                case .accepted:
                    break
                case let .rejected(reason):
                    guard Self.codexFallbackPublicationRejectionIsRetryable(reason) else {
                        abandonCodexFallbackQueue(
                            session: session,
                            reason: "Codex queued follow-up was cancelled because terminal publication was permanently rejected (\(reason))."
                        )
                        return false
                    }
                    mcpRuntime?.handleObservedMCPStateChange(for: session)
                    return false
                case .stale:
                    session.mcpFollowUpRunPending = false
                    abandonCodexFallbackQueue(
                        session: session,
                        reason: "Codex queued follow-up was cancelled because terminal publication became stale."
                    )
                    mcpRuntime?.handleObservedMCPStateChange(for: session)
                    return false
                }
                guard session.codexFallbackQueue.first?.id == head.id,
                      session.codexFallbackQueue.first?.state == .eligibleForSuccessor(completedTurnID: turnID)
                else {
                    session.mcpFollowUpRunPending = false
                    mcpRuntime?.handleObservedMCPStateChange(for: session)
                    return false
                }
                if head.externalInputFence?.isCurrent() == false {
                    // The publication names this entry. Do not swap in another payload after it
                    // committed; use the existing recovery path to return siblings to drafts.
                    abandonCodexFallbackQueue(
                        session: session,
                        reason: "The queued input's originating route changed before dispatch."
                    )
                    return false
                }
                guard let claimedHead = claimCodexFallbackHead(
                    session: session,
                    expectedQueueID: head.id,
                    beginsSuccessorAttempt: true
                ) else {
                    mcpRuntime?.handleObservedMCPStateChange(for: session)
                    return false
                }
                session.codexFallbackSuccessorDispatchTask?.cancel()
                session.codexFallbackSuccessorDispatchTask = Task { @MainActor [weak self, weak session, claimedHead] in
                    defer {
                        if !Task.isCancelled {
                            session?.codexFallbackSuccessorDispatchTask = nil
                        }
                    }
                    guard let self, let session else { return }
                    await dispatchClaimedCodexFallback(claimedHead, session: session)
                }
                return true
            }
        )
    }

    private static func codexFallbackPublicationRejectionIsRetryable(_ reason: String) -> Bool {
        switch reason {
        case "activation_replaced",
             "different_commit_already_published",
             "missing_successor_epoch",
             "missing_terminal_publication_envelope",
             "session_or_activation_mismatch",
             "stale_activation",
             "unknown_epoch",
             "view_model_deallocated":
            false
        default:
            true
        }
    }

    func scheduleCodexFallbackSuccessorRetryIfNeeded(
        session: AgentTabSession,
        request: AgentRunTerminalCommitBarrier.Request,
        providerSuccessor: AgentRunTerminalCommitBarrier.ProviderSuccessor
    ) {
        guard session.codexFallbackSuccessorRetryTask == nil,
              let head = session.codexFallbackQueue.first,
              head.id == providerSuccessor.id,
              case .eligibleForSuccessor = head.state
        else { return }
        session.codexFallbackSuccessorRetryTask = Task { @MainActor [weak self, weak session] in
            defer { session?.codexFallbackSuccessorRetryTask = nil }
            var retryDelayNanos: UInt64 = 10_000_000
            var attempts = 0
            while !Task.isCancelled {
                guard let self, let session,
                      let head = session.codexFallbackQueue.first,
                      head.id == providerSuccessor.id,
                      case .eligibleForSuccessor = head.state,
                      let terminalCommitBarrier
                else { return }
                guard attempts < Self.maxCodexFallbackSuccessorRetryAttempts else {
                    abandonCodexFallbackQueue(
                        session: session,
                        reason: "Codex queued follow-up timed out waiting for terminal commit."
                    )
                    return
                }
                attempts += 1
                _ = await terminalCommitBarrier.commit(request)
                guard session.codexFallbackQueue.first?.id == providerSuccessor.id,
                      session.codexFallbackQueue.first?.state == head.state
                else { return }
                try? await Task.sleep(nanoseconds: retryDelayNanos)
                retryDelayNanos = min(retryDelayNanos * 2, 1_000_000_000)
            }
        }
    }

    func abandonCodexFallbackQueueBlockedByTerminalTurn(
        _ completedIdentity: AgentTabSession.CodexAuthoritativeTurnIdentity?,
        status: CodexNativeSessionController.TurnStatus,
        session: AgentTabSession
    ) {
        guard status != .completed,
              let completedIdentity
        else { return }
        let blocker = codexFallbackBlockingTurn(for: completedIdentity)
        let queuedDependsOnCompletedTurn = session.codexFallbackQueue.contains {
            $0.blockingTurn == blocker
        }
        let inFlightDependsOnCompletedTurn = session.codexFallbackDispatchInFlight?.blockingTurn == blocker
        guard queuedDependsOnCompletedTurn || inFlightDependsOnCompletedTurn else { return }
        abandonCodexFallbackQueue(
            session: session,
            reason: "Codex queued follow-ups were cancelled because the turn they followed ended with \(status)."
        )
    }

    static func normalizedCodexSelectionModelRaw(from raw: String?) -> String {
        AgentCodexSelectionPolicy.normalizedModelRaw(from: raw)
    }

    func shouldShowNativeSlashCommand(
        _ command: NativeSlashCommand,
        session: AgentTabSession
    ) -> Bool {
        switch command {
        case .compact:
            !session.runState.isActive && hasKnownCodexThread(session)
        case .goal:
            CodexGoalSupport.isEnabled
        case .computerUse:
            CodexComputerUseWorkflow.isEnabled
        }
    }

    func hasKnownCodexThread(_ session: AgentTabSession) -> Bool {
        if session.codexController?.hasActiveThread == true {
            return true
        }
        return hasPersistedCodexThreadMetadata(session)
    }

    func hasPersistedCodexThreadMetadata(_ session: AgentTabSession) -> Bool {
        if let conversationID = session.codexConversationID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !conversationID.isEmpty
        {
            return true
        }
        if let rolloutPath = session.codexRolloutPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rolloutPath.isEmpty
        {
            return true
        }
        return false
    }

    private func isHeadlessAgent(_: AgentProviderKind) -> Bool {
        false
    }

    func stopCodexToolTracking(
        for session: AgentTabSession
    ) {
        guard let controller = toolTrackingByTabID.removeValue(forKey: session.tabID) else { return }
        Task { await controller.stopTracking() }
    }

    func stopCodexToolTrackingAndWait(
        for session: AgentTabSession
    ) async {
        guard let controller = toolTrackingByTabID.removeValue(forKey: session.tabID) else { return }
        await controller.stopTracking()
    }

    func handleProviderSwitch(
        from oldAgent: AgentProviderKind,
        to newAgent: AgentProviderKind,
        session: AgentTabSession
    ) {
        if oldAgent != newAgent {
            // Pending Claude occupancy belongs to the old provider, not the shared usage object.
            session.codexContextUsage?.awaitingPostCompactionUsage = nil
        }
        if isHeadlessAgent(oldAgent) || isHeadlessAgent(newAgent) {
            session.providerSessionID = nil
            session.providerCleanupHandle = nil
        }
        if oldAgent == .codexExec, newAgent != .codexExec {
            // Closed before any teardown rotates the controller generation: leaving it would encode a
            // spent repair cycle on a session that no longer has a Codex catalog to repair.
            if session.codexSessionLinkCatalogRepairCycle != nil {
                catalogDiagnosticsSink.record(.repairTransition(
                    runID: session.runID,
                    tabID: session.tabID,
                    outcome: .closedProviderChanged
                ))
            }
            session.codexSessionLinkCatalogRepairCycle = nil
            cancelCodexThreadNameSync(for: session.tabID)
            cancelCodexIdleShutdown(for: session.tabID)
            cancelCodexTransportClosedFallback(for: session.tabID)
            stopCodexStallWatchdog(for: session.tabID)
            if let controller = session.codexController {
                retireCodexController(
                    controller,
                    tabID: session.tabID,
                    source: "provider-switch",
                    includesComputerUse: session.codexControllerFeatureState?.computerUseEnabled == true
                )
            }
            clearCodexControllerInstanceState(for: session)
            session.codexComputerUseArmingRequestID = nil
            session.pendingCodexComputerUseActivation = nil
            session.codexEventTask?.cancel()
            session.codexEventTask = nil
            session.codexEventTaskRunID = nil
            session.codexLastEventAt = nil
            stopCodexToolTracking(for: session)
            resetCodexWatchdogState(session)
            resetCodexResumeTimeoutState(for: session)
            session.codexOversizedResumeTarget = nil
            session.clearCodexConversationIdentity()
            session.codexRolloutPath = nil
            session.providerCleanupHandle = nil
            session.codexContextUsage = nil
            usageRuntime.clearContextUsageSnapshot(for: session)
            session.codexModel = nil
            session.codexReasoningEffort = nil
            session.codexNeedsReconnect = false
            session.codexNativeStartupDisposition = nil
        }
    }

    func handleToolPreferencesChanged(for session: AgentTabSession) {
        guard session.selectedAgent == .codexExec else { return }
        cancelCodexIdleShutdown(for: session.tabID)
        session.codexToolPreferencesGeneration += 1
        session.codexNeedsReconnect = true
        guard !session.runState.isActive else {
            updateCodexStallWatchdogState(for: session)
            return
        }
        // Keep the controller warm, but reconnect on the next send so thread-level
        // config overrides are rebuilt from current preferences. Active turns keep
        // their existing settings until the next turn starts.
        stopCodexToolTracking(for: session)
    }
}
