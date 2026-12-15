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
                if session.selectedAgent.acpProviderID != nil {
                    scheduleTypedACPFollowUp(session: session, instruction: instruction, launch: prepareSessionLaunch(session))
                } else {
                    let instruction = instruction.retainingStopFence(instruction.stopFence ?? AgentRunStartStopFence(session: session))
                    guard let owner = scope else { return }
                    let launch = prepareSessionLaunch(session)
                    enqueue(owner: owner, session: session) { [self] in
                        await performFollowUp(session: session, instruction: instruction, launch: launch)
                    }
                }
            },
            startTypedACPFollowUpRun: { [self] session, instruction in
                scheduleTypedACPFollowUp(session: session, instruction: instruction, launch: prepareSessionLaunch(session))
            },
            signalMCPInstructionDelivered: { [self] session in
                await scope?.appHooks.onSignalMCPInstructionDelivered(session)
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
    private func enqueue(owner: AgentSessionRuntimeStore.Scope, session: AgentTabSession, operation: @escaping () async -> Void) -> Task<Void, Never> {
        let identity = ObjectIdentifier(session)
        let id = UUID()
        let task = Task { [self, owner] in
            defer {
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
            if owner.sessions[session.tabID] === session,
               stopFence.binding == session.persistentSessionBindingIdentity,
               let draft = instruction.localDraftText
            {
                restore(draft, session: session, owner: owner, reason: "cancelled start")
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
        let scheduled = AgentTabSession.ScheduledACPFollowUp(id: UUID(), instruction: instruction, stopFence: stopFence)
        session.scheduledACPFollowUp = scheduled
        enqueue(owner: owner, session: session) { [self] in
            #if DEBUG
                defer { test_didFinishScheduledACPFollowUpStart?() }
                await test_beforeScheduledACPFollowUpStart?()
            #endif
            guard session.scheduledACPFollowUp?.id == scheduled.id else { return }
            let outcome = AgentRunStartOutcomeRecorder()
            var revoked = false
            if owner.sessions[session.tabID] === session, !owner.isRetiring,
               !owner.hasReleasedWriterClaims, stopFence.permitsStart(of: session)
            {
                if let current = recomposeACPManagedFollowUpIfNeeded(instruction, session: session, owner: owner) {
                    outcome.acpInitialProvenance = current.acpManagedContext?.segments.map {
                        .init(
                            sourceID: $0.optimisticUserItemID ?? $0.id,
                            providerText: $0.providerText,
                            managed: $0.managed,
                            runtimeInputAdmission: $0.runtimeInputAdmission
                        )
                    }
                    await launch?.start(session, current.retainingStopFence(stopFence), outcome)
                } else {
                    revoked = true
                }
            }
            guard let settled = session.scheduledACPFollowUp, settled.id == scheduled.id else { return }
            session.scheduledACPFollowUp = nil
            if outcome.outcome.didStart || revoked {
                for item in settled.queuedInstructions where !item.stopFence.permitsStart(of: session) {
                    withdrawACPManagedFollowUpRows(item.instruction.acpManagedContext, session: session, owner: owner)
                }
                let eligible = settled.queuedInstructions.filter { $0.stopFence.permitsStart(of: session) }
                let cancelledDrafts = settled.queuedInstructions
                    .filter { !$0.stopFence.permitsStart(of: session) }
                    .filter { $0.stopFence.binding == session.persistentSessionBindingIdentity }
                    .compactMap(\.instruction.localDraftText)
                if owner.sessions[session.tabID] === session, !cancelledDrafts.isEmpty {
                    restore(cancelledDrafts.joined(separator: "\n"), session: session, owner: owner, reason: "cancelled start")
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
                        scheduleTypedACPFollowUp(session: session, instruction: next, launch: launch)
                    }
                }
            } else if owner.sessions[session.tabID] === session {
                withdrawACPManagedFollowUpRows(settled.instruction.acpManagedContext, session: session, owner: owner)
                for item in settled.queuedInstructions {
                    withdrawACPManagedFollowUpRows(item.instruction.acpManagedContext, session: session, owner: owner)
                }
                let drafts = ([AgentTabSession.ScheduledACPFollowUp.QueuedInstruction(
                    instruction: settled.instruction, stopFence: settled.stopFence
                )] + settled.queuedInstructions)
                    .filter { $0.stopFence.binding == session.persistentSessionBindingIdentity }
                    .compactMap(\.instruction.localDraftText)
                if !drafts.isEmpty {
                    restore(drafts.joined(separator: "\n"), session: session, owner: owner, reason: "failed start")
                }
            }
            if session.scheduledACPFollowUp == nil {
                session.mcpFollowUpRunPending = false
                owner.appHooks.onObservedMCPStateChange(session)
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
        var revokedManaged: [AgentTabSession.ACPSteeringManagedContext] = []

        for segment in context.segments {
            if let managed = segment.managed {
                let admissionOK = segment.runtimeInputAdmission?.isCurrent() != false
                if admissionOK, session.admitsManagedACPSteering(managed) {
                    surviving.append(segment)
                } else {
                    revokedManaged.append(managed)
                }
            } else {
                surviving.append(segment)
            }
        }

        if !revokedManaged.isEmpty {
            withdrawACPManagedEntries(revokedManaged, session: session, owner: owner)
        }
        guard !surviving.isEmpty else { return nil }
        if surviving.count == context.segments.count {
            return instruction
        }

        let steeringTexts = surviving
            .map(\.providerText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !steeringTexts.isEmpty else { return nil }

        let recomposedProviderText = steeringTexts.joined(separator: "\n\n")

        let localDrafts = surviving
            .filter { $0.managed == nil }
            .map(\.draftText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let survivingManagedContext: AgentRunPendingInstruction.ACPManagedFollowUpContext? =
            surviving.contains(where: { $0.managed != nil })
                ? .init(segments: surviving)
                : nil

        return AgentRunPendingInstruction(
            providerText: recomposedProviderText,
            localDraftText: localDrafts.isEmpty ? nil : localDrafts.joined(separator: "\n"),
            stopFence: instruction.stopFence,
            skipsSlashExpansion: instruction.skipsSlashExpansion,
            acpManagedContext: survivingManagedContext
        )
    }

    private func withdrawACPManagedFollowUpRows(
        _ context: AgentRunPendingInstruction.ACPManagedFollowUpContext?,
        session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope
    ) {
        guard let context else { return }
        withdrawACPManagedEntries(context.managedEntries, session: session, owner: owner)
    }

    private func withdrawACPManagedEntries(
        _ entries: [AgentTabSession.ACPSteeringManagedContext],
        session: AgentTabSession,
        owner: AgentSessionRuntimeStore.Scope
    ) {
        var removedRow = false
        for managed in entries {
            let candidate = managed.endpoint
            if session.tabID == candidate.tabID,
               session.activeAgentSessionID == candidate.sessionID,
               session.persistentSessionBindingIdentity?.generation == candidate.persistentBindingGeneration,
               session.bindingTransitionGeneration == candidate.bindingTransitionGeneration,
               let index = session.items.firstIndex(where: {
                   $0.id == managed.attributedItemID && $0.crossSessionAttribution == managed.attribution
               })
            {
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
        await enqueue(owner: owner, session: session) { [self] in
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
            owner.appHooks.onObservedMCPStateChange(session)
            return
        }
        let fence = instruction.stopFence ?? AgentRunStartStopFence(session: session)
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
            owner.appHooks.onObservedMCPStateChange(session)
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

    private func restore(_ draft: String, session: AgentTabSession, owner: AgentSessionRuntimeStore.Scope, reason: String) {
        owner.drafts.restore(
            tabID: session.tabID, text: draft,
            message: "Restored local ACP follow-up after \(reason)", strategy: .prependAlways
        )
    }
}
