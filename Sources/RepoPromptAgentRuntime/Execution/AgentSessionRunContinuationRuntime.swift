import Foundation
import RepoPromptInstrumentation

/// Owns follow-up producers and recovery, not a second run lifecycle. Each admitted producer
/// retains its request's startup composition until settlement; presentation is not its task owner.
@MainActor
package final class AgentSessionRunContinuationRuntime {
    package struct Launch {
        package typealias Start = @MainActor (AgentTabSession, AgentTabSession.PendingInstruction, AgentRunStartOutcomeRecorder) async -> Void
        package let start: Start

        package init(start: @escaping Start) {
            self.start = start
        }
    }

    private weak var scope: AgentSessionRuntimeStore.Scope?
    private var pendingStarts: [ObjectIdentifier: [UUID: Task<Void, Never>]] = [:]
    package var hasPendingStarts: Bool {
        !pendingStarts.isEmpty
    }

    package func hasPendingStarts(for session: AgentTabSession) -> Bool {
        pendingStarts[ObjectIdentifier(session)]?.isEmpty == false
    }

    #if DEBUG
        package var test_beforeScheduledACPFollowUpStart: (@MainActor () async -> Void)?
        package var test_didFinishScheduledACPFollowUpStart: (@MainActor () -> Void)?
    #endif

    package init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    package func makeRunHooks(prepareLaunch: @escaping () -> Launch?) -> AgentRunContinuationHooks {
        makeRunHooks(prepareSessionLaunch: { _ in prepareLaunch() })
    }

    /// Capture the originating command before enqueueing a producer, not after its suspension.
    package func makeRunHooks(prepareSessionLaunch: @escaping (AgentTabSession) -> Launch?) -> AgentRunContinuationHooks {
        .init(
            startFollowUpRun: { [self] session, instruction in
                if instruction.queuedTurn == nil, session.selectedAgent.acpProviderID != nil {
                    scheduleTypedACPFollowUp(session: session, instruction: instruction, launch: prepareSessionLaunch(session))
                } else {
                    let instruction = instruction.retainingStopFence(instruction.stopFence ?? AgentRunStartStopFence(session: session))
                    guard let owner = scope else { return }
                    let originalMembership = owner.membership(of: session)
                    let launch = prepareSessionLaunch(session)
                    enqueue(owner: owner, session: session, dispatch: instruction) { [self] in
                        guard instruction.queuedTurn == nil || originalMembership?.isCurrent == true else { return }
                        await performFollowUp(session: session, instruction: instruction, launch: launch)
                    }
                }
            },
            startTypedACPFollowUpRun: { [self] session, instruction in
                scheduleTypedACPFollowUp(session: session, instruction: instruction, launch: prepareSessionLaunch(session))
            },
            signalMCPInstructionDelivered: { [self] session in
                await scope?.appDelegate?.onSignalMCPInstructionDelivered(for: session)
            }
        )
    }

    /// Cancelled waiters still join the originating producers. Task cancellation is not a drain receipt.
    package func drainPendingStarts(for session: AgentTabSession? = nil) async {
        guard let owner = scope else { return }
        defer { withExtendedLifetime(owner) {} }
        let identity = session.map(ObjectIdentifier.init)
        while true {
            let task = if let identity {
                pendingStarts[identity]?.values.first
            } else {
                pendingStarts.values.first?.values.first
            }
            guard let task else { return }
            await task.value
        }
    }

    @discardableResult
    private func enqueue(
        owner: AgentSessionRuntimeStore.Scope, session: AgentTabSession,
        dispatch: AgentRunPendingInstruction? = nil, operation: @escaping () async -> Void
    ) -> Task<Void, Never> {
        if let dispatch { session.composerState.beginDispatch(dispatch) }
        let identity = ObjectIdentifier(session)
        let id = UUID()
        let task = Task { [self, owner] in
            defer {
                if let id = dispatch?.queuedTurn?.id { session.composerState.finishDispatch(id) }
                pendingStarts[identity]?.removeValue(forKey: id)
                if pendingStarts[identity]?.isEmpty == true { pendingStarts.removeValue(forKey: identity) }
                owner.noteSettlementChanged()
                withExtendedLifetime(owner) {}
            }
            await operation()
        }
        pendingStarts[identity, default: [:]][id] = task
        return task
    }

    package func scheduleTypedACPFollowUp(
        session: AgentTabSession,
        instruction: AgentTabSession.PendingInstruction,
        capturedStopFence: AgentRunStartStopFence? = nil,
        launch: Launch?
    ) {
        guard let owner = scope else { return }
        let stopFence = capturedStopFence ?? instruction.stopFence ?? AgentRunStartStopFence(session: session)
        guard owner.sessions[session.tabID] === session, !owner.hasReleasedWriterClaims,
              !owner.isRetiring, stopFence.permitsStart(of: session)
        else {
            withdrawACPManagedFollowUpRows(instruction.acpManagedContext, session: session, owner: owner)
            if owner.sessions[session.tabID] === session, stopFence.binding == session.persistentSessionBindingIdentity {
                restore([instruction], session: session, owner: owner, reason: "cancelled start")
            }
            return
        }
        session.mcpFollowUpRunPending = true
        if var scheduled = session.scheduledACPFollowUp {
            // The first producer owns composition for the whole batch. Appended instructions
            // retain their individual Stop fences, not a second launcher or task owner.
            scheduled.queuedInstructions.append(.init(instruction: instruction, stopFence: stopFence))
            session.scheduledACPFollowUp = scheduled
            session.isDirty = true
            owner.presentation.bindingChanged(session)
            owner.persistence.scheduleSave(for: session)
            return
        }
        let membership = owner.membership(of: session)?.identity
        let scheduled = AgentTabSession.ScheduledACPFollowUp(id: UUID(), instruction: instruction, stopFence: stopFence)
        session.scheduledACPFollowUp = scheduled
        enqueue(owner: owner, session: session) { [self, owner, session] in
            #if DEBUG
                defer { test_didFinishScheduledACPFollowUpStart?() }
                await test_beforeScheduledACPFollowUpStart?()
            #endif
            guard session.scheduledACPFollowUp?.id == scheduled.id else { return }
            guard membership != nil, owner.membership(of: session)?.identity == membership else {
                retireDisownedSchedule(session)
                return
            }
            let outcome = AgentRunStartOutcomeRecorder(allowsStartup: {
                !Task.isCancelled && !owner.isRetiring && !owner.hasReleasedWriterClaims
                    && membership != nil && owner.membership(of: session)?.identity == membership
                    && session.scheduledACPFollowUp?.id == scheduled.id && stopFence.permitsStart(of: session)
            })
            var revoked = false
            if outcome.allowsStartup() {
                if let current = recomposeACPManagedFollowUpIfNeeded(instruction, session: session, owner: owner) {
                    if current.acpManagedContext != nil {
                        let delivery = AgentACPSteeringAttemptLedger.InitialDelivery { [weak self, weak session, weak owner] sent in
                            guard !sent, let self, let session, let owner, !owner.hasReleasedWriterClaims,
                                  owner.membership(of: session)?.identity == membership,
                                  session.persistentSessionBindingIdentity == stopFence.binding else { return }
                            withdrawACPManagedFollowUpRows(current.acpManagedContext, session: session, owner: owner)
                            restore([current], session: session, owner: owner, reason: "unwritten prompt")
                        }
                        outcome.acpInitialDelivery = delivery
                        session.scheduledACPFollowUp?.initialDelivery = delivery
                    }
                    outcome.acpInitialProvenance = current.acpManagedContext?.segments.map {
                        .init(
                            sourceID: $0.optimisticUserItemID ?? $0.id,
                            providerText: $0.providerText,
                            managed: $0.managed,
                            runtimeInputAdmission: $0.runtimeInputAdmission
                        )
                    }
                    if outcome.allowsStartup() {
                        await launch?.start(session, current.retainingStopFence(stopFence), outcome)
                    }
                } else {
                    revoked = true
                }
            }
            guard let settled = session.scheduledACPFollowUp, settled.id == scheduled.id else { return }
            guard owner.membership(of: session)?.identity == membership else {
                retireDisownedSchedule(session)
                return
            }
            session.scheduledACPFollowUp = nil
            if outcome.outcome.didStart || settled.initialDelivery?.installed == true || revoked {
                for item in settled.queuedInstructions where !item.stopFence.permitsStart(of: session) {
                    withdrawACPManagedFollowUpRows(item.instruction.acpManagedContext, session: session, owner: owner)
                }
                let eligible = settled.queuedInstructions.filter { $0.stopFence.permitsStart(of: session) }
                let cancelled = settled.queuedInstructions
                    .filter { !$0.stopFence.permitsStart(of: session) && $0.stopFence.binding == session.persistentSessionBindingIdentity }
                    .map(\.instruction)
                if owner.sessions[session.tabID] === session {
                    restore(cancelled, session: session, owner: owner, reason: "cancelled start")
                }
                if session.runState.isActive {
                    session.pendingInstructions.append(contentsOf: eligible.map { $0.instruction.retainingStopFence($0.stopFence) })
                } else {
                    for next in eligible {
                        scheduleTypedACPFollowUp(session: session, instruction: next.instruction, capturedStopFence: next.stopFence, launch: launch)
                    }
                    // A revoked head produced no run whose terminal could advance the FIFO.
                    while revoked, session.scheduledACPFollowUp == nil, !session.pendingInstructions.isEmpty,
                          owner.sessions[session.tabID] === session, !owner.isRetiring, !owner.hasReleasedWriterClaims
                    {
                        let next = session.pendingInstructions.removeFirst()
                        if next.queuedTurn != nil {
                            await performFollowUp(session: session, instruction: next, launch: launch)
                            break
                        }
                        scheduleTypedACPFollowUp(session: session, instruction: next, launch: launch)
                    }
                }
            } else if owner.sessions[session.tabID] === session {
                withdrawACPManagedFollowUpRows(settled.instruction.acpManagedContext, session: session, owner: owner)
                for item in settled.queuedInstructions {
                    withdrawACPManagedFollowUpRows(item.instruction.acpManagedContext, session: session, owner: owner)
                }
                let failed = ([AgentTabSession.ScheduledACPFollowUp.QueuedInstruction(
                    instruction: settled.instruction, stopFence: settled.stopFence
                )] + settled.queuedInstructions)
                    .filter { $0.stopFence.binding == session.persistentSessionBindingIdentity }
                    .map(\.instruction)
                restore(failed, session: session, owner: owner, reason: "failed start")
            }
            if session.scheduledACPFollowUp == nil {
                session.mcpFollowUpRunPending = false
                owner.appDelegate?.onObservedMCPStateChange(for: session)
            }
        }
    }

    /// On reacquisition only retire the captured producer. Rows, drafts and file chips
    /// belong to the new writer even if the session object itself survived.
    private func retireDisownedSchedule(_ session: AgentTabSession) {
        guard let old = session.scheduledACPFollowUp else { return }
        session.scheduledACPFollowUp = nil
        session.mcpFollowUpRunPending = false
        for instruction in [old.instruction] + old.queuedInstructions.map(\.instruction) {
            for segment in instruction.acpManagedContext?.segments ?? [] {
                segment.managed?.sink.resolve(.unconfirmed(message: "The ACP writer changed before delivery."))
            }
        }
    }

    /// Revalidates each segment of a coalesced ACP managed rollover in FIFO order. Withdraws
    /// only revoked/invalid managed segments and recomposes surviving siblings so one invalid
    /// producer never discards still-authorized siblings.
    private func recomposeACPManagedFollowUpIfNeeded(
        _ instruction: AgentTabSession.PendingInstruction,
        session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope
    ) -> AgentTabSession.PendingInstruction? {
        guard let context = instruction.acpManagedContext else { return instruction }
        var surviving: [AgentTabSession.ACPSteeringInstruction] = []
        var revokedManaged: [AgentTabSession.ACPSteeringInstruction] = []
        var revokedLocal: [AgentTabSession.ACPSteeringInstruction] = []
        for segment in context.segments {
            let admissionOK = segment.runtimeInputAdmission?.isCurrent() != false
            if let managed = segment.managed {
                if admissionOK, session.admitsManagedACPSteering(managed) {
                    surviving.append(segment)
                } else {
                    revokedManaged.append(segment)
                }
            } else if admissionOK {
                surviving.append(segment)
            } else if segment.runtimeInputAdmission?.ownsCleanup() != false {
                revokedLocal.append(segment)
            }
        }
        if surviving.count == context.segments.count {
            return instruction
        }

        let steeringTexts = surviving
            .map(\.providerText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        let recomposedProviderText = steeringTexts.joined(separator: "\n\n")

        let localDrafts = surviving
            .filter { $0.managed == nil }
            .map(\.draftText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let survivingManagedContext = AgentRunPendingInstruction.ACPManagedFollowUpContext(segments: surviving)

        let current = AgentRunPendingInstruction(
            providerText: recomposedProviderText,
            localDraftText: localDrafts.isEmpty ? nil : localDrafts.joined(separator: "\n"),
            stopFence: instruction.stopFence,
            skipsSlashExpansion: instruction.skipsSlashExpansion,
            acpManagedContext: survivingManagedContext
        )
        // Restore callbacks may synchronously stop the producer. Only the surviving
        // segments still belong to Stop or a refusal of the next launch.
        session.scheduledACPFollowUp?.instruction = current
        if !revokedLocal.isEmpty {
            restore(
                [.init(providerText: "", localDraftText: nil, acpManagedContext: .init(segments: revokedLocal))],
                session: session,
                owner: owner,
                reason: "expired input"
            )
        }

        if !revokedManaged.isEmpty {
            withdrawACPManagedEntries(revokedManaged, session: session, owner: owner)
        }
        return steeringTexts.isEmpty ? nil : current
    }

    private func withdrawACPManagedFollowUpRows(
        _ context: AgentRunPendingInstruction.ACPManagedFollowUpContext?,
        session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope
    ) {
        guard let context else { return }
        withdrawACPManagedEntries(context.segments, session: session, owner: owner)
    }

    private func withdrawACPManagedEntries(
        _ entries: [AgentTabSession.ACPSteeringInstruction],
        session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope
    ) {
        var removedRow = false
        for entry in entries {
            guard let managed = entry.managed else { continue }
            guard entry.runtimeInputAdmission?.ownsCleanup() != false else {
                managed.sink.resolve(.unconfirmed(message: "The ACP writer changed before delivery."))
                continue
            }
            let candidate = managed.endpoint
            if session.tabID == candidate.tabID,
               session.activeAgentSessionID == candidate.sessionID,
               session.persistentSessionBindingIdentity?.generation == candidate.persistentBindingGeneration,
               session.bindingTransitionGeneration == candidate.bindingTransitionGeneration,
               let index = session.items.firstIndex(where: {
                   $0.id == managed.attributedItemID && $0.crossSessionAttribution == managed.attribution
               })
            {
                session.isDirty = true
                _ = session.removeItem(at: index)
                removedRow = true
            }
            managed.sink.resolve(.notAccepted(
                message: "The ACP steer was withdrawn before the provider accepted it."
            ))
        }
        if removedRow {
            session.isDirty = true
            owner.presentation.bindingChanged(session)
            owner.persistence.scheduleSave(for: session)
        }
    }

    package func startFollowUp(
        session: AgentTabSession,
        instruction: AgentTabSession.PendingInstruction,
        launch: Launch?
    ) async {
        guard let owner = scope else { return }
        let instruction = instruction.retainingStopFence(instruction.stopFence ?? AgentRunStartStopFence(session: session))
        let originalMembership = owner.membership(of: session)
        await enqueue(owner: owner, session: session, dispatch: instruction) { [self] in
            guard instruction.queuedTurn == nil || originalMembership?.isCurrent == true else { return }
            await performFollowUp(session: session, instruction: instruction, launch: launch)
        }.value
    }

    private func performFollowUp(
        session: AgentTabSession,
        instruction: AgentTabSession.PendingInstruction,
        launch: Launch?
    ) async {
        guard let owner = scope else { return }
        defer { withExtendedLifetime(owner) {} }
        guard owner.sessions[session.tabID] === session, !owner.hasReleasedWriterClaims else {
            if session.scheduledACPFollowUp == nil { session.mcpFollowUpRunPending = false }
            #if DEBUG
                session.perfRecorder.increment("run.followUp.dropped.staleSession", tabID: session.tabID)
                session.perfRecorder.event("run.followUp.dropped", tabID: session.tabID, fields: ["reason": "staleSession"])
            #endif
            owner.appDelegate?.onObservedMCPStateChange(for: session)
            return
        }
        let fence = instruction.stopFence ?? AgentRunStartStopFence(session: session)
        if let turn = instruction.queuedTurn {
            await dispatchQueuedTurn(turn, instruction: instruction, fence: fence, session: session, owner: owner, launch: launch)
            return
        }
        let outcome = AgentRunStartOutcomeRecorder()
        let admitted = !owner.isRetiring && fence.permitsStart(of: session) && launch != nil
        if admitted {
            await launch?.start(session, instruction.retainingStopFence(fence), outcome)
        }
        if !admitted, owner.sessions[session.tabID] === session,
           session.scheduledACPFollowUp == nil,
           fence.binding == session.persistentSessionBindingIdentity
        {
            session.mcpFollowUpRunPending = false
            owner.appDelegate?.onObservedMCPStateChange(for: session)
        }
        if !outcome.outcome.didStart,
           owner.sessions[session.tabID] === session, fence.permitsStart(of: session),
           session.selectedAgent.usesClaudeNativeRuntime,
           session.activeRunOwnership.map({ session.claudeTerminalAnchor?.0 == $0 }) == true
        {
            session.pendingInstructions.insert(instruction.retainingStopFence(fence), at: 0)
            session.isDirty = true
            owner.presentation.bindingChanged(session)
            owner.persistence.scheduleSave(for: session)
        }
    }

    /// The prior turn has published its terminal state. Only now should the queued input
    /// start a transcript row and a fresh elapsed-time anchor.
    private func dispatchQueuedTurn(
        _ turn: AgentQueuedComposerTurn, instruction: AgentRunPendingInstruction, fence: AgentRunStartStopFence,
        session: AgentTabSession, owner: AgentSessionRuntimeStore.Scope, launch: Launch?
    ) async {
        let membership = owner.membership(of: session)
        func isCurrent() -> Bool {
            membership?.isCurrent == true && session.persistentSessionBindingIdentity == fence.binding
        }
        func recover(_ reason: String? = nil, clearReservation: Bool = true) {
            guard isCurrent() else { return }
            session.composerState.finishDispatch(turn.id)
            if clearReservation, fence == AgentRunStartStopFence(session: session) { session.mcpFollowUpRunPending = false }
            if owner.drafts.recoverRetiringTurn(instruction, for: session) {
                owner.appDelegate?.onObservedMCPStateChange(for: session)
                return
            }
            if owner.drafts.recoverFileQueue(session, head: instruction, message: reason ?? "Restored queued messages that could not start") {
                owner.appDelegate?.onObservedMCPStateChange(for: session)
                return
            }
            owner.drafts.restoreRejectedSubmission(
                session: session, draftText: turn.restorationText(for: session, draft: instruction.localDraftText ?? ""),
                attachments: turn.attachments, taggedFiles: turn.tags,
                workflow: turn.workflow, workflowMutationGeneration: turn.workflowGeneration,
                message: reason ?? "Restored a queued message that could not start"
            )
            owner.appDelegate?.onObservedMCPStateChange(for: session)
        }
        session.composerState.beginDispatch(instruction)
        defer { session.composerState.finishDispatch(turn.id) }
        if !turn.attachments.isEmpty {
            guard session.selectedAgent.usesClaudeNativeRuntime || session.selectedAgent.acpProviderID != nil else {
                recover("This provider cannot start the queued file turn.")
                return
            }
            let missing = await Task.detached(priority: .userInitiated) { [files = turn.attachments] in
                AgentQueuedDraft.unavailableFiles(files)
            }.value
            guard missing.isEmpty else {
                recover("A queued file is unavailable. Review your attachments before sending.")
                return
            }
        }
        guard let launch, !Task.isCancelled, !owner.isRetiring, isCurrent(), fence.permitsStart(of: session),
              !session.runState.isActive, !session.isComposerSubmissionInFlight, session.pendingHandoff.providerSwitchDelivery == nil
        else {
            recover()
            return
        }
        let row = AgentChatItem(
            id: turn.id, kind: .user, text: turn.displayText, attachments: turn.attachments, taggedFileAttachments: turn.tags,
            sequenceIndex: session.nextSequenceIndex, workflow: turn.workflow
        )
        let rollback = owner.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: row)
        session.composerState.publishDispatch(turn.id)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        let outcome = AgentRunStartOutcomeRecorder(allowsStartup: {
            !Task.isCancelled && !owner.isRetiring && isCurrent() && fence.permitsStart(of: session)
        })
        var reservationID: UUID?
        if !turn.attachments.isEmpty {
            outcome.onQueuedFileReservation = { id in
                reservationID = id
                owner.appDelegate?.protectQueuedFiles(for: session, reservationID: id)
                session.composerState.finishDispatch(turn.id)
            }
        }
        func settleRow(sent: Bool, reason: String? = nil, producerInstalled: Bool) {
            defer {
                if let reservationID {
                    owner.appDelegate?.settleQueuedFiles(for: session, reservationID: reservationID, sent: sent)
                }
            }
            guard isCurrent() else { return }
            session.settleLocalComposerOrigin(candidate, disposition: sent ? .retained : .rolledBack)
            guard !sent else { return }
            if let index = session.items.firstIndex(where: { $0.id == row.id }) {
                let newerTurn = session.items.dropFirst(index + 1).contains { $0.kind == .user }
                _ = session.removeItem(at: index)
                if newerTurn {
                    session.pendingTurnRuntimeAnchors.removeAll { $0.userItemID == row.id }
                } else {
                    owner.turnTiming.rollbackAgentTurnUserAnchor(rollback, session: session)
                }
            }
            recover(reason, clearReservation: !producerInstalled)
            session.isDirty = true
            owner.presentation.bindingChanged(session)
            owner.persistence.scheduleSave(for: session)
        }
        if session.selectedAgent.acpProviderID != nil {
            outcome.acpInitialDelivery = .init { sent in
                settleRow(sent: sent, producerInstalled: true)
            }
        } else if session.selectedAgent.usesClaudeNativeRuntime {
            outcome.queuedClaudeDelivery = { sent in
                settleRow(sent: sent, producerInstalled: true)
            }
        }
        guard outcome.allowsStartup() else {
            settleRow(sent: false, producerInstalled: false)
            return
        }
        await launch.start(session, instruction, outcome)
        if outcome.acpInitialDelivery?.installed != true, !outcome.queuedClaudeDeliveryInstalled {
            if case let .startFailed(reason) = outcome.outcome {
                settleRow(sent: false, reason: reason, producerInstalled: false)
                return
            }
            settleRow(sent: true, producerInstalled: false)
        }
        guard isCurrent() else { return }
        session.isDirty = true
        owner.presentation.bindingChanged(session)
        owner.persistence.scheduleSave(for: session)
    }

    private func restore(
        _ instructions: [AgentRunPendingInstruction], session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope, reason: String
    ) {
        let drafts = instructions.compactMap(\.restorableDraftText)
        let local = instructions.flatMap(\.localACPSegments)
        guard !drafts.isEmpty || !local.isEmpty else { return }
        owner.drafts.restoreRejectedSubmission(
            session: session, draftText: drafts.joined(separator: "\n"),
            attachments: local.flatMap(\.attachments), taggedFiles: local.flatMap(\.taggedFileAttachments),
            workflow: nil, workflowMutationGeneration: nil, message: "Restored local ACP follow-up after \(reason)"
        )
    }
}
