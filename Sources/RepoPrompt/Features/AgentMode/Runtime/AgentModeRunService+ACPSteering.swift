import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

extension AgentModeRunService {
    @discardableResult
    func submitQueuedACPSteeringIfSupported(session: AgentTabSession) async -> Bool {
        guard session.selectedAgent.acpProviderID != nil,
              session.runState == .running
        else {
            return false
        }

        // If a flush task is already draining the queue, just return — it will
        // pick up the newly appended instruction on its next loop iteration.
        guard session.acpSteeringFlushTask == nil else {
            steeringDebugLog("[AgentRunSteeringWake] ACP flush already active tab=\(session.tabID) queue=\(session.pendingACPSteeringInstructions.count)")
            return true
        }
        guard !session.pendingACPSteeringInstructions.isEmpty else { return false }

        guard let runID = session.runID,
              let ownership = session.activeRunOwnership,
              let controller = session.acpController,
              let ledger = session.acpSteeringAttemptLedger,
              ledger.ownership == ownership
        else { return false }
        let runAttemptID = ownership.attemptID

        // The prompt has settled, but the event consumer still owns the outcome.
        // Accept new input into the same queue without attempting another write.
        if ledger.phase == .awaitingTerminal { return true }

        // During warm/fresh startup before consumer + A wire write complete, keep input
        // queued; `ledger.onReady` will start the flush once ready without polling.
        if ledger.phase == .starting {
            steeringDebugLog("[AgentRunSteeringWake] ACP steering deferred until attempt ready tab=\(session.tabID) attempt=\(runAttemptID) queue=\(session.pendingACPSteeringInstructions.count)")
            return true
        }
        guard ledger.isReady else { return false }

        let tabID = session.tabID
        let flushStopFence = AgentRunStartStopFence(session: session)
        let flushID = UUID()
        session.acpSteeringFlushID = flushID
        steeringDebugLog("[AgentRunSteeringWake] ACP flush start tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingACPSteeringInstructions.count)")
        session.acpSteeringFlushTask = Task { [weak self, weak session, controller, ledger] in
            guard let self, let session else { return }
            defer {
                if session.acpSteeringFlushID == flushID {
                    session.acpSteeringFlushTask = nil
                    session.acpSteeringFlushID = nil
                }
                if session.acpSteeringFlushTask == nil,
                   session.runState == .running,
                   session.selectedAgent.acpProviderID != nil,
                   session.acpSteeringAttemptLedger?.isReady == true,
                   !session.pendingACPSteeringInstructions.isEmpty
                {
                    Task { @MainActor [weak self, weak session] in
                        guard let self, let session else { return }
                        _ = await self.submitQueuedACPSteeringIfSupported(session: session)
                    }
                }
            }

            while true {
                guard !Task.isCancelled, session.acpSteeringFlushID == flushID else { return }
                guard ledger.isReady,
                      isCurrentACPSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID, controller: controller)
                else {
                    requeueQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                        reason: "stale ACP steering attempt before MCP idle wait",
                        stopFence: flushStopFence
                    )
                    return
                }
                guard !session.pendingACPSteeringInstructions.isEmpty else { return }

                if let first = session.pendingACPSteeringInstructions.first,
                   first.targetRunID != runID || first.targetRunAttemptID != runAttemptID
                {
                    requeueLeadingACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        while: { $0.targetRunID != runID || $0.targetRunAttemptID != runAttemptID },
                        reason: "queued ACP steering target no longer matches active run",
                        stopFence: flushStopFence
                    )
                    continue
                }

                let cancelFirst = !controller.steersWithoutCancellingPrompt

                // Wait for all active MCP tool executions to finish before interrupting.
                steeringDebugLog("[AgentRunSteeringWake] ACP flush waiting MCP idle tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingACPSteeringInstructions.count)")
                do {
                    try await session.awaitObserverWaitRelease(runID: runID, runAttemptID: runAttemptID)
                    try await dependencies.awaitNoActiveMCPTools(runID)
                    steeringDebugLog("[AgentRunSteeringWake] ACP flush MCP idle returned tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) queue=\(session.pendingACPSteeringInstructions.count)")
                } catch {
                    steeringDebugLog("[AgentRunSteeringWake] ACP flush MCP idle cancelled tab=\(tabID) runID=\(runID) attempt=\(runAttemptID) error=\(error)")
                    guard !Task.isCancelled, session.acpSteeringFlushID == flushID,
                          session.acpController === controller else { return }
                    requeueQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                        reason: "ACP steering MCP idle wait was cancelled",
                        stopFence: flushStopFence
                    )
                    return
                }

                guard !Task.isCancelled, session.acpSteeringFlushID == flushID,
                      session.acpController === controller
                else {
                    return
                }
                guard ledger.isReady,
                      isCurrentACPSteeringAttempt(session: session, runID: runID, runAttemptID: runAttemptID, controller: controller),
                      !session.pendingACPSteeringInstructions.isEmpty
                else {
                    requeueQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                        reason: "stale ACP steering attempt after MCP idle wait",
                        stopFence: flushStopFence
                    )
                    return
                }

                // Slash-expansion groups may differ even when several local entries
                // lost admission together. Recover them in queue order before splitting.
                if let revoked = session.pendingACPSteeringInstructions.first(where: {
                    $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID
                        && $0.managed == nil && $0.runtimeInputAdmission?.isCurrent() == false
                }) {
                    withdrawQueuedManagedACPSteering(id: revoked.id, session: session, stopFence: flushStopFence)
                    continue
                }
                let queuedBatch = Array(session.pendingACPSteeringInstructions.prefix(while: {
                    $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID
                        && $0.skipsSlashExpansion == session.pendingACPSteeringInstructions.first?.skipsSlashExpansion
                }))
                guard !queuedBatch.isEmpty else { continue }
                session.pendingACPSteeringInstructions.removeFirst(queuedBatch.count)
                let steeringBatch = currentACPSteeringInstructions(queuedBatch, session: session)
                guard !steeringBatch.isEmpty else {
                    session.pendingNonCodexUserInputTokenQueue.removeFirst(min(queuedBatch.count, session.pendingNonCodexUserInputTokenQueue.count))
                    continue
                }

                let batchID = UUID()
                let batchProvenance = steeringBatch.map { instruction in
                    AgentACPSteeringAttemptLedger.ReplayableUserIntent(
                        sourceID: instruction.optimisticUserItemID ?? instruction.id,
                        providerText: instruction.providerText,
                        managed: instruction.managed,
                        runtimeInputAdmission: instruction.runtimeInputAdmission
                    )
                }
                let batchSourceIDs = Set(batchProvenance.map(\.sourceID))
                let interruptedIntents: [AgentACPSteeringAttemptLedger.ReplayableUserIntent] = cancelFirst
                    ? ledger.interruptedMessages(
                        excluding: batchSourceIDs,
                        isManagedCurrent: { managed, admission in
                            session.admitsManagedACPSteering(managed)
                                && admission?.isCurrent() != false
                        }
                    )
                    : []
                let interruptedIntentsAreCurrent = { [weak session] () -> Bool in
                    guard let session else { return false }
                    return interruptedIntents.allSatisfy { intent in
                        guard let managed = intent.managed else { return true }
                        return session.admitsManagedACPSteering(managed)
                            && intent.runtimeInputAdmission?.isCurrent() != false
                    }
                }

                let providerTextForSend = coalescedACPProviderText(
                    for: steeringBatch,
                    interrupted: interruptedIntents,
                    cancelFirst: cancelFirst
                )
                var dequeuedUserInputTokens: [Int] = []
                let retainedIDs = Set(steeringBatch.map(\.id))
                for instruction in queuedBatch {
                    guard !session.pendingNonCodexUserInputTokenQueue.isEmpty else { break }
                    let tokens = session.pendingNonCodexUserInputTokenQueue.removeFirst()
                    if retainedIDs.contains(instruction.id) { dequeuedUserInputTokens.append(tokens) }
                }
                let steeringUserInputTokens = dequeuedUserInputTokens.count == steeringBatch.count
                    ? dequeuedUserInputTokens.reduce(0, +)
                    : hooks.usage.estimateRuntimeTokens(providerTextForSend)

                let writeReceipt = ACPAgentSessionController.PromptWriteReceipt { [weak ledger] in
                    Task { @MainActor in
                        batchProvenance.forEach { $0.managed?.sink.resolve(.delivered(.providerPromptWritten)) }
                        ledger?.recordConfirmedWrite(batchID: batchID, messages: batchProvenance)
                    }
                }
                guard ledger.reserveBatch(
                    batchID: batchID,
                    entries: steeringBatch,
                    writeReceipt: writeReceipt
                ) != nil else {
                    requeueACPSteeringAsFollowUp(
                        steeringBatch, tabID: tabID, session: session,
                        reason: "ACP steering attempt ledger closed before batch reservation",
                        stopFence: flushStopFence
                    )
                    return
                }

                var preparationRefused = false
                let augmentedSteeringText = await hooks.providerInput.augmentUserMessageForProviderSend(
                    providerTextForSend,
                    steeringBatch.flatMap(\.attachments),
                    steeringBatch.flatMap { $0.providerTaggedFileAttachments ?? $0.taggedFileAttachments },
                    session, steeringBatch.contains(where: \.skipsSlashExpansion),
                    {
                        if Task.isCancelled || session.acpSteeringFlushID != flushID
                            || session.acpController !== controller
                            || !ledger.canWrite(batchID: batchID)
                        {
                            preparationRefused = true
                        }
                        return !preparationRefused
                    }
                )
                // If the terminal cut or Stop already claimed and recovered this batch while
                // augmentation was suspended, do not write or double-recover it.
                guard !ledger.wasClaimedForRecovery(batchID: batchID) else { return }
                // Augmentation suspended. A retired flush owns this dequeued batch, which teardown
                // cannot see in the queue; withdraw it rather than requeueing into a dead controller.
                guard augmentedSteeringText.dispatchIsCurrent(), !preparationRefused, !Task.isCancelled,
                      session.acpSteeringFlushID == flushID,
                      session.acpController === controller,
                      ledger.canWrite(batchID: batchID)
                else {
                    ledger.releaseInFlight(batchID: batchID)
                    withdrawManagedACPSteering(steeringBatch, session: session, stopFence: flushStopFence)
                    restoreLocalACPSteeringDrafts(steeringBatch, tabID: tabID, session: session, stopFence: flushStopFence)
                    return
                }
                // Re-prove every attributed endpoint before the provider call; if one went stale,
                // never send the already-coalesced batch containing it.
                guard flushStopFence.permitsStart(of: session),
                      hooks.queuedWorkRecovery.isCurrentSessionBinding(session, flushStopFence)
                else {
                    ledger.releaseInFlight(batchID: batchID)
                    withdrawManagedACPSteering(steeringBatch, session: session, stopFence: flushStopFence)
                    restoreLocalACPSteeringDrafts(steeringBatch, tabID: tabID, session: session, stopFence: flushStopFence)
                    return
                }
                let stillCurrent = currentACPSteeringInstructions(steeringBatch, session: session)
                if stillCurrent.count != steeringBatch.count || !interruptedIntentsAreCurrent() {
                    ledger.releaseInFlight(batchID: batchID)
                    if !interruptedIntentsAreCurrent()
                        || steeringBatch.contains(where: { $0.runtimeInputAdmission?.isCurrent() == false })
                    {
                        let ids = Set(stillCurrent.map(\.id))
                        let retainedTokens = dequeuedUserInputTokens.enumerated().compactMap { index, tokens in
                            index < steeringBatch.count && ids.contains(steeringBatch[index].id) ? tokens : nil
                        }
                        session.pendingACPSteeringInstructions.insert(contentsOf: stillCurrent, at: 0)
                        session.pendingNonCodexUserInputTokenQueue.insert(contentsOf: retainedTokens, at: 0)
                        continue // Recompose healthy siblings/predecessor; never send revoked managed text.
                    }
                    requeueACPSteeringAsFollowUp(
                        stillCurrent, tabID: tabID, session: session,
                        reason: "ACP steering endpoint changed during preparation",
                        stopFence: flushStopFence
                    )
                    return
                }
                var exceededBudget = false
                let sent = await submitActiveACPPromptIfSupported(
                    session: session,
                    messageForRun: augmentedSteeringText.text,
                    attachments: steeringBatch.flatMap(\.attachments),
                    targetRunID: runID,
                    targetRunAttemptID: runAttemptID,
                    targetController: controller,
                    batchID: batchID,
                    ledger: ledger,
                    writeReceipt: writeReceipt,
                    inputResourcesAreCurrent: {
                        augmentedSteeringText.dispatchIsCurrent()
                            && ledger.canWrite(batchID: batchID)
                            && interruptedIntentsAreCurrent()
                            && steeringBatch.allSatisfy { instruction in
                                instruction.runtimeInputAdmission?.isCurrent() != false
                                    && instruction.managed.map { session.admitsManagedACPSteering($0) } != false
                            }
                    }, validateInputResources: augmentedSteeringText.validateResources,
                    onBudgetRefusal: { exceededBudget = true }
                )
                if !Task.isCancelled, session.acpSteeringFlushID == flushID,
                   session.acpController === controller,
                   hooks.queuedWorkRecovery.isCurrentSessionBinding(session, flushStopFence)
                {
                    if sent || writeReceipt.wasWritten {
                        hooks.usage.addUserInputTokensToActiveNonCodexTurn(steeringUserInputTokens, session)
                        hooks.providerInput.recordTaggedFileFailures(augmentedSteeringText.failures, session)
                    }
                    // An uncertain handoff write must not rearm that text for the next prompt.
                    hooks.providerInput.recordPendingHandoffSendOutcome(session, sent || writeReceipt.mayHaveBeenWritten)
                }
                if !sent, writeReceipt.mayHaveBeenWritten {
                    // A lost response or uncertain pipe write cannot prove that the provider
                    // missed the prompt. Do not replay it or release its managed idempotency key.
                    ledger.finishPrompt(batchID: batchID, confirmedMessages: nil)
                    for sink in steeringBatch.compactMap({ $0.managed?.sink }) {
                        if writeReceipt.wasWritten {
                            sink.resolve(.delivered(.providerPromptWritten))
                        } else {
                            sink.resolve(.unconfirmed(message: AgentSessionLinkSendFailure.steerUnconfirmed.message))
                        }
                    }
                    // Recover any pending C independently of uncertain B if the run is no longer active.
                    if !session.runState.isActive {
                        let pendingForAttempt = removePendingACPSteeringInstructions(
                            from: session,
                            where: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID }
                        )
                        if !pendingForAttempt.isEmpty {
                            if session.runState == .completed, session.acpController != nil {
                                requeueACPSteeringAsFollowUp(
                                    pendingForAttempt, tabID: tabID, session: session,
                                    reason: "pending C after uncertain B completed",
                                    stopFence: flushStopFence
                                )
                            } else {
                                withdrawManagedACPSteering(pendingForAttempt, session: session, stopFence: flushStopFence)
                                restoreLocalACPSteeringDrafts(pendingForAttempt, tabID: tabID, session: session, stopFence: flushStopFence)
                            }
                        }
                    }
                    return
                }
                if sent {
                    ledger.finishPrompt(batchID: batchID, confirmedMessages: batchProvenance)
                    steeringBatch.forEach { $0.managed?.sink.resolve(.delivered(.providerPromptWritten)) }
                    await hooks.continuation.signalMCPInstructionDelivered(session)
                    return
                } else {
                    // If the terminal cut or Stop already claimed and recovered this unwritten
                    // batch, do not double-recover or re-insert it.
                    guard !ledger.wasClaimedForRecovery(batchID: batchID) else { return }
                    let wasActuallyCancelled = ledger.inFlight?.wasActuallyCancelled == true
                    ledger.releaseInFlight(batchID: batchID)
                    // A definite size refusal cannot become a warm follow-up with the same input.
                    guard !exceededBudget, !Task.isCancelled, session.acpSteeringFlushID == flushID,
                          session.acpController === controller,
                          flushStopFence.permitsStart(of: session),
                          hooks.queuedWorkRecovery.isCurrentSessionBinding(session, flushStopFence)
                    else {
                        withdrawManagedACPSteering(steeringBatch, session: session, stopFence: flushStopFence)
                        restoreLocalACPSteeringDrafts(steeringBatch, tabID: tabID, session: session, stopFence: flushStopFence)
                        return
                    }
                    // If the run already ended in failure/cancel OR the predecessor was actually
                    // cancelled (whose abandoned `.cancelled` terminal will not trigger a
                    // completed-only follow-up), restore local drafts and withdraw managed entries
                    // immediately so nothing is stranded or re-entered into the dying attempt.
                    if wasActuallyCancelled || (!session.runState.isActive && session.runState != .completed) {
                        withdrawManagedACPSteering(steeringBatch, session: session, stopFence: flushStopFence)
                        restoreLocalACPSteeringDrafts(steeringBatch, tabID: tabID, session: session, stopFence: flushStopFence)
                        return
                    }
                    if !interruptedIntentsAreCurrent()
                        || steeringBatch.contains(where: {
                            $0.runtimeInputAdmission?.isCurrent() == false
                                || ($0.managed.map { !session.admitsManagedACPSteering($0) } ?? false)
                        })
                    {
                        let retained = currentACPSteeringInstructions(steeringBatch, session: session)
                        let ids = Set(retained.map(\.id))
                        let retainedTokens = dequeuedUserInputTokens.enumerated().compactMap { index, tokens in
                            index < steeringBatch.count && ids.contains(steeringBatch[index].id) ? tokens : nil
                        }
                        session.pendingACPSteeringInstructions.insert(contentsOf: retained, at: 0)
                        session.pendingNonCodexUserInputTokenQueue.insert(contentsOf: retainedTokens, at: 0)
                        continue
                    }
                    session.pendingACPSteeringInstructions.insert(contentsOf: steeringBatch, at: 0)
                    if !dequeuedUserInputTokens.isEmpty {
                        session.pendingNonCodexUserInputTokenQueue.insert(contentsOf: dequeuedUserInputTokens, at: 0)
                    }
                    requeueQueuedACPSteeringAsFollowUp(
                        tabID: tabID,
                        session: session,
                        matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                        reason: "ACP interrupt+prompt send returned false",
                        stopFence: flushStopFence
                    )
                    return
                }
            }
        }

        return true
    }

    /// Exact synchronous terminal cut invoked by `ACPIntegratedAgentModeRunner` BEFORE
    /// `terminalCommitBarrier.commit` reserves any follow-up. Closes the attempt ledger,
    /// claims any proven-unwritten in-flight batch plus pending same-attempt entries, and
    /// either places eligible successors into `session.pendingInstructions` (for completed
    /// healthy controllers) or restores local drafts and withdraws managed inputs (for
    /// failed/cancelled terminals).
    func settleACPSteeringForTerminal(
        session: AgentTabSession,
        ownership: AgentRunOwnership,
        controller: ACPAgentSessionController?,
        terminalState: AgentSessionRunState
    ) {
        let ledger = session.acpSteeringAttemptLedger?.ownership == ownership
            ? session.acpSteeringAttemptLedger : nil
        let unwrittenInFlight = ledger?.close(ownership: ownership, reason: "terminal.\(terminalState.rawValue)")
        if let ledger, session.acpSteeringAttemptLedger === ledger {
            // Release the slot even when old preparation is suspended. An admitted write
            // must finish settling its own receipt without blocking a successor attempt.
            if ledger.inFlight == nil { session.acpSteeringFlushTask?.cancel() }
            session.acpSteeringFlushTask = nil
            session.acpSteeringFlushID = nil
            session.acpSteeringAttemptLedger = nil
        }
        let attemptID = ownership.attemptID
        let pendingForAttempt = removePendingACPSteeringInstructions(
            from: session,
            where: { $0.targetRunAttemptID == attemptID }
        )
        let allUnwritten = (unwrittenInFlight ?? []) + pendingForAttempt
        let stopFence = AgentRunStartStopFence(session: session)
        let supportsCompletedFollowUp = terminalState == .completed && controller != nil

        if supportsCompletedFollowUp {
            if !allUnwritten.isEmpty {
                enqueueACPSteeringIntoPendingInstructions(
                    allUnwritten,
                    tabID: session.tabID,
                    session: session,
                    stopFence: stopFence
                )
            }
        } else {
            if !allUnwritten.isEmpty {
                withdrawManagedACPSteering(allUnwritten, session: session, stopFence: stopFence)
                restoreLocalACPSteeringDrafts(allUnwritten, tabID: session.tabID, session: session, stopFence: stopFence)
            }
            // These entries already passed through steering. Once their successor fails,
            // no managed envelope may be returned by a later wait or sent on a new run.
            let rollovers = session.pendingInstructions.filter { $0.acpManagedContext != nil }
            session.pendingInstructions.removeAll { $0.acpManagedContext != nil }
            for entry in rollovers {
                withdrawManagedACPSteering(entry.acpManagedContext?.segments ?? [], session: session, stopFence: entry.stopFence)
            }
            let local = rollovers.filter { $0.stopFence?.binding == session.persistentSessionBindingIdentity }.flatMap(\.localACPSegments)
            restoreLocalACPSteeringDrafts(local, tabID: session.tabID, session: session, stopFence: stopFence)
        }
    }

    private func isCurrentACPSteeringAttempt(
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID,
        controller: ACPAgentSessionController
    ) -> Bool {
        session.runState == .running
            && session.selectedAgent.acpProviderID != nil
            && session.runID == runID
            && session.activeRunAttemptID == runAttemptID
            && session.acpController === controller
    }

    private func removePendingACPSteeringInstructions(
        from session: AgentTabSession,
        where shouldRemove: (AgentTabSession.ACPSteeringInstruction) -> Bool
    ) -> [AgentTabSession.ACPSteeringInstruction] {
        var removed: [AgentTabSession.ACPSteeringInstruction] = []
        var kept: [AgentTabSession.ACPSteeringInstruction] = []
        var keptTokens: [Int] = []
        let hasAlignedTokens = session.pendingNonCodexUserInputTokenQueue.count == session.pendingACPSteeringInstructions.count
        for (index, instruction) in session.pendingACPSteeringInstructions.enumerated() {
            if shouldRemove(instruction) {
                removed.append(instruction)
            } else {
                kept.append(instruction)
                if hasAlignedTokens {
                    keptTokens.append(session.pendingNonCodexUserInputTokenQueue[index])
                }
            }
        }
        if !removed.isEmpty {
            session.pendingACPSteeringInstructions = kept
            if hasAlignedTokens {
                session.pendingNonCodexUserInputTokenQueue = keptTokens
            } else {
                session.pendingNonCodexUserInputTokenQueue.removeFirst(
                    min(removed.count, session.pendingNonCodexUserInputTokenQueue.count)
                )
            }
        }
        return removed
    }

    private func requeueQueuedACPSteeringAsFollowUp(
        tabID: UUID,
        session: AgentTabSession,
        matching shouldRequeue: (AgentTabSession.ACPSteeringInstruction) -> Bool,
        reason: String,
        stopFence: AgentRunStartStopFence
    ) {
        guard stopFence.permitsStart(of: session) else { return }
        let instructions = removePendingACPSteeringInstructions(from: session, where: shouldRequeue)
        guard !instructions.isEmpty else { return }
        requeueACPSteeringAsFollowUp(
            instructions, tabID: tabID, session: session, reason: reason,
            stopFence: stopFence
        )
    }

    private func requeueLeadingACPSteeringAsFollowUp(
        tabID: UUID,
        session: AgentTabSession,
        while shouldRequeue: (AgentTabSession.ACPSteeringInstruction) -> Bool,
        reason: String,
        stopFence: AgentRunStartStopFence
    ) {
        guard stopFence.permitsStart(of: session) else { return }
        let instructions = Array(session.pendingACPSteeringInstructions.prefix(while: shouldRequeue))
        guard !instructions.isEmpty else { return }
        session.pendingACPSteeringInstructions.removeFirst(instructions.count)
        session.pendingNonCodexUserInputTokenQueue.removeFirst(
            min(instructions.count, session.pendingNonCodexUserInputTokenQueue.count)
        )
        requeueACPSteeringAsFollowUp(instructions, tabID: tabID, session: session, reason: reason, stopFence: stopFence)
    }

    private func coalescedACPProviderText(
        for instructions: [AgentTabSession.ACPSteeringInstruction],
        interrupted: [AgentACPSteeringAttemptLedger.ReplayableUserIntent] = [],
        cancelFirst: Bool
    ) -> String {
        let steeringTexts = instructions
            .map(\.providerText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !steeringTexts.isEmpty else { return "" }
        guard cancelFirst else { return steeringTexts.joined(separator: "\n\n") }

        let steeringSourceIDs = Set(instructions.map { $0.optimisticUserItemID ?? $0.id })
        var seenInterruptedSourceIDs = Set<UUID>()
        let interruptedTexts = interrupted.compactMap { intent -> String? in
            let text = intent.providerText
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !steeringSourceIDs.contains(intent.sourceID),
                  seenInterruptedSourceIDs.insert(intent.sourceID).inserted
            else {
                return nil
            }
            return text
        }

        guard !interruptedTexts.isEmpty || steeringTexts.count > 1 else {
            return steeringTexts[0]
        }

        let interruptedSection = interruptedTexts.isEmpty ? "" : """
        <interrupted_user_messages>
        \(interruptedTexts.enumerated().map { index, text in
            "<message index=\"\(index + 1)\">\n\(text)\n</message>"
        }.joined(separator: "\n"))
        </interrupted_user_messages>

        """
        let steeringSection = """
        <steering_messages>
        \(steeringTexts.enumerated().map { index, text in
            "<message index=\"\(index + 1)\">\n\(text)\n</message>"
        }.joined(separator: "\n"))
        </steering_messages>
        """

        return """
        \(interruptedSection)\(steeringSection)

        The active ACP prompt was cancelled so this steering could be delivered. Treat the interrupted user messages, if any, followed by the steering messages above as the latest user messages in chronological order.
        """
    }

    func withdrawManagedACPSteering(
        _ instructions: [AgentTabSession.ACPSteeringInstruction],
        session: AgentTabSession,
        stopFence: AgentRunStartStopFence? = nil
    ) {
        let mayMutateOriginalBinding = stopFence.map {
            hooks.queuedWorkRecovery.isCurrentSessionBinding(session, $0)
        } ?? true
        var removedRow = false
        for instruction in instructions {
            guard let managed = instruction.managed else { continue }
            if mayMutateOriginalBinding, instruction.runtimeInputAdmission?.ownsCleanup() != false,
               let index = session.items.firstIndex(where: { $0.id == managed.attributedItemID })
            {
                _ = session.removeItem(at: index)
                removedRow = true
            }
            if instruction.runtimeInputAdmission?.ownsCleanup() == false {
                managed.sink.resolve(.unconfirmed(message: "The originating ACP writer changed before input settlement."))
            } else {
                managed.sink.resolve(.notAccepted(message: "The ACP steer was withdrawn before the provider accepted it."))
            }
        }
        if removedRow {
            session.isDirty = true
            hooks.bindingObservation.updateBindings(session)
            hooks.persistence.scheduleSave(session)
        }
    }

    private func currentACPSteeringInstructions(
        _ instructions: [AgentTabSession.ACPSteeringInstruction],
        session: AgentTabSession
    ) -> [AgentTabSession.ACPSteeringInstruction] {
        var revoked: [AgentTabSession.ACPSteeringInstruction] = []
        let current = instructions.filter { instruction in
            guard let managed = instruction.managed else {
                guard instruction.runtimeInputAdmission?.isCurrent() == false else { return true }
                revoked.append(instruction)
                return false
            }
            guard session.admitsManagedACPSteering(managed), instruction.runtimeInputAdmission?.isCurrent() != false else {
                withdrawManagedACPSteering([instruction], session: session)
                return false
            }
            return true
        }
        // Restoration prepends to the composer. Batch the revoked entries in arrival order.
        if !revoked.isEmpty {
            restoreLocalACPSteeringDrafts(revoked, tabID: session.tabID, session: session)
        }
        return current
    }

    #if DEBUG
        func test_resumeStaleACPFlush(
            session: AgentTabSession,
            runID: UUID,
            runAttemptID: UUID,
            stopFence: AgentRunStartStopFence
        ) {
            requeueQueuedACPSteeringAsFollowUp(
                tabID: session.tabID, session: session,
                matching: { $0.targetRunID == runID && $0.targetRunAttemptID == runAttemptID },
                reason: "test stale ACP flush", stopFence: stopFence
            )
        }

        func test_requeueDequeuedACPSteeringAfterStop(
            _ instructions: [AgentTabSession.ACPSteeringInstruction],
            session: AgentTabSession,
            stopFence: AgentRunStartStopFence
        ) {
            requeueACPSteeringAsFollowUp(
                instructions, tabID: session.tabID, session: session,
                reason: "test stopped ACP flush", stopFence: stopFence
            )
        }
    #endif

    func withdrawQueuedManagedACPSteering(id: UUID, session: AgentTabSession, stopFence: AgentRunStartStopFence) {
        let queue = session.pendingACPSteeringInstructions
        guard let target = queue.first(where: { $0.id == id }) else { return }
        // Several local callbacks may lose their admission together. Withdraw that
        // set once so the callbacks cannot prepend text or attachments in reverse.
        let indices = queue.indices.filter { index in
            let entry = queue[index]
            return entry.id == id || (
                target.managed == nil && entry.managed == nil
                    && entry.targetRunID == target.targetRunID && entry.targetRunAttemptID == target.targetRunAttemptID
                    && entry.runtimeInputAdmission?.isCurrent() == false
            )
        }
        for index in indices.reversed() {
            session.pendingACPSteeringInstructions.remove(at: index)
            if index < session.pendingNonCodexUserInputTokenQueue.count {
                session.pendingNonCodexUserInputTokenQueue.remove(at: index)
            }
        }
        let withdrawn = indices.map { queue[$0] }
        restoreLocalACPSteeringDrafts(withdrawn, tabID: session.tabID, session: session, stopFence: stopFence)
        withdrawManagedACPSteering(withdrawn, session: session, stopFence: stopFence)
    }

    /// Submission can lose the flush race to a terminal/attempt transition. The run service owns
    /// typed follow-up recovery too; no presentation is needed to retain managed provider text.
    func settleRejectedACPSteeringSubmission(
        id: UUID, session: AgentTabSession, stopFence: AgentRunStartStopFence
    ) {
        guard stopFence.permitsStart(of: session),
              let index = session.pendingACPSteeringInstructions.firstIndex(where: { $0.id == id }) else { return }
        let queued = session.pendingACPSteeringInstructions.remove(at: index)
        if index < session.pendingNonCodexUserInputTokenQueue.count {
            session.pendingNonCodexUserInputTokenQueue.remove(at: index)
        }
        requeueACPSteeringAsFollowUp(
            [queued], tabID: session.tabID, session: session,
            reason: "submission lost active flush admission", stopFence: stopFence
        )
    }

    /// Enqueues unwritten same-attempt ACP steering directly into `session.pendingInstructions`
    /// during the synchronous terminal cut BEFORE `terminalCommitBarrier.commit` reserves the
    /// next completed-run follow-up (never calls `startTypedACPFollowUpRun` directly).
    private func enqueueACPSteeringIntoPendingInstructions(
        _ instructions: [AgentTabSession.ACPSteeringInstruction],
        tabID: UUID,
        session: AgentTabSession,
        stopFence: AgentRunStartStopFence
    ) {
        requeueACPSteeringAsFollowUp(
            instructions, tabID: tabID, session: session,
            reason: "ACP completed terminal cut rollover",
            stopFence: stopFence,
            allowImmediateFollowUpLaunch: false
        )
    }

    private func requeueACPSteeringAsFollowUp(
        _ instructions: [AgentTabSession.ACPSteeringInstruction],
        tabID: UUID,
        session: AgentTabSession,
        reason: String,
        stopFence: AgentRunStartStopFence,
        allowImmediateFollowUpLaunch: Bool = true
    ) {
        guard stopFence.permitsStart(of: session) else {
            withdrawManagedACPSteering(instructions, session: session, stopFence: stopFence)
            restoreLocalACPSteeringDrafts(instructions, tabID: tabID, session: session, stopFence: stopFence)
            return
        }
        // On a non-active, non-completed session (failed/cancelled), never enqueue into
        // `pendingInstructions` or claim `.queuedFollowUp` for a queue that won't drain.
        if allowImmediateFollowUpLaunch,
           !session.runState.isActive,
           !(session.runState == .completed && session.acpController != nil)
        {
            withdrawManagedACPSteering(instructions, session: session, stopFence: stopFence)
            restoreLocalACPSteeringDrafts(instructions, tabID: tabID, session: session, stopFence: stopFence)
            return
        }
        let qualified = currentACPSteeringInstructions(instructions, session: session)
        // The generic pending-instruction queue cannot retain an external route proof.
        // Withdraw these producers instead of replaying their text on an unfenced successor.
        let external = qualified.filter { $0.runtimeInputAdmission?.externalInputFence != nil }
        withdrawManagedACPSteering(external, session: session, stopFence: stopFence)
        var current = qualified.filter { $0.runtimeInputAdmission?.externalInputFence == nil }
        // A local-only successor carries typed files. A managed message must not
        // cause an unsent local file to be included in its follow-up prompt.
        if current.contains(where: { $0.managed != nil }) {
            let localFiles = current.filter {
                $0.managed == nil && (!$0.attachments.isEmpty || !$0.taggedFileAttachments.isEmpty || $0.providerTaggedFileAttachments?.isEmpty == false)
            }
            if !localFiles.isEmpty {
                restoreLocalACPSteeringDrafts(
                    localFiles, tabID: tabID, session: session, stopFence: stopFence, removeUnsentRows: true
                )
                let restoredIDs = Set(localFiles.map(\.id))
                current.removeAll { restoredIDs.contains($0.id) }
            }
        }
        guard !current.isEmpty else { return }
        if let first = current.first, current.contains(where: { $0.skipsSlashExpansion != first.skipsSlashExpansion }) {
            var groups: [[AgentTabSession.ACPSteeringInstruction]] = []
            for instruction in current {
                if groups.last?.first?.skipsSlashExpansion == instruction.skipsSlashExpansion {
                    groups[groups.count - 1].append(instruction)
                } else {
                    groups.append([instruction])
                }
            }
            let startsTypedFollowUp = allowImmediateFollowUpLaunch && session.runState == .completed && session.acpController != nil
            if startsTypedFollowUp {
                for group in groups {
                    requeueACPSteeringAsFollowUp(
                        group, tabID: tabID, session: session, reason: reason,
                        stopFence: stopFence,
                        allowImmediateFollowUpLaunch: true
                    )
                }
            } else {
                // Insert in reverse order at index 0 so intra-batch FIFO order is preserved while
                // keeping steering rollovers ahead of existing queued follow-ups.
                for index in stride(from: groups.count - 1, through: 0, by: -1) {
                    requeueACPSteeringAsFollowUp(
                        groups[index], tabID: tabID, session: session, reason: reason,
                        stopFence: stopFence,
                        allowImmediateFollowUpLaunch: false
                    )
                }
            }
            return
        }
        let providerText = coalescedACPProviderText(
            for: current,
            interrupted: [],
            cancelFirst: false
        )
        guard !providerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            current.forEach { $0.managed?.sink.resolve(.notAccepted(message: "The ACP steer contained no provider text.")) }
            return
        }
        let localDrafts = current.filter { $0.managed == nil }
            .map(\.draftText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let followUp = AgentTabSession.PendingInstruction(
            providerText: providerText,
            localDraftText: localDrafts.isEmpty ? nil : localDrafts.joined(separator: "\n"),
            stopFence: stopFence,
            skipsSlashExpansion: current.contains(where: \.skipsSlashExpansion),
            acpManagedContext: .init(segments: current)
        )
        current.forEach { $0.managed?.sink.resolve(.delivered(.queuedFollowUp)) }
        if allowImmediateFollowUpLaunch, session.runState == .completed, session.acpController != nil {
            session.mcpFollowUpRunPending = true
            hooks.continuation.startTypedACPFollowUpRun(session, followUp)
            return
        }
        session.pendingInstructions.insert(followUp, at: 0)
        session.isDirty = true
        hooks.bindingObservation.updateBindings(session)
        hooks.persistence.scheduleSave(session)
    }

    func restoreLocalACPSteeringDrafts(
        _ instructions: [AgentTabSession.ACPSteeringInstruction],
        tabID: UUID,
        session: AgentTabSession,
        stopFence: AgentRunStartStopFence? = nil,
        removeUnsentRows: Bool = false
    ) {
        if let stopFence,
           !hooks.queuedWorkRecovery.isCurrentSessionBinding(session, stopFence)
        {
            return
        }
        let local = instructions.filter { $0.managed == nil && $0.runtimeInputAdmission?.ownsCleanup() != false }
        var removed = false
        if removeUnsentRows {
            let unsent = Set(local.compactMap(\.optimisticUserItemID))
            for index in session.items.indices.reversed() {
                let row = session.items[index]
                guard unsent.contains(row.id), row.kind == .user, row.crossSessionAttribution == nil else { continue }
                _ = session.removeItem(at: index)
                removed = true
            }
        }
        if AgentSessionDraftRuntime.restoreAttachments(
            session: session, attachments: local.flatMap(\.attachments), taggedFiles: local.flatMap(\.taggedFileAttachments)
        ) || removed {
            session.isDirty = true
            hooks.bindingObservation.updateBindings(session)
            hooks.persistence.scheduleSave(session)
        }
        let drafts = local
            .map(\.draftText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !drafts.isEmpty else { return }
        hooks.queuedWorkRecovery.restoreDraftText(
            session, drafts.joined(separator: "\n"), "Restored unsent local ACP steering", .prependAlways
        )
    }
}
