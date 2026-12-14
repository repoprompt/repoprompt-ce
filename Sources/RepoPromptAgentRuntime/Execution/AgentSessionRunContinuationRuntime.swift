import Foundation
import RepoPromptInstrumentation

/// Owns follow-up producers and recovery, not a second run lifecycle. Each admitted producer
/// retains its request's startup composition until settlement; presentation is not its task owner.
@MainActor
package final class AgentSessionRunContinuationRuntime {
    package struct Launch {
        package let start: @MainActor (AgentTabSession, AgentTabSession.PendingInstruction, AgentRunStartOutcomeRecorder) async -> Void

        package init(
            start: @escaping @MainActor (AgentTabSession, AgentTabSession.PendingInstruction, AgentRunStartOutcomeRecorder) async -> Void
        ) {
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
                    enqueue(owner: owner, session: session) { [self] in
                        guard instruction.queuedTurn == nil || originalMembership?.isCurrent == true else { return }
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
            if owner.sessions[session.tabID] === session, !owner.isRetiring,
               !owner.hasReleasedWriterClaims, stopFence.permitsStart(of: session)
            {
                await launch?.start(session, instruction.retainingStopFence(stopFence), outcome)
            }
            guard let settled = session.scheduledACPFollowUp, settled.id == scheduled.id else { return }
            session.scheduledACPFollowUp = nil
            if outcome.outcome.didStart {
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
                }
            } else if owner.sessions[session.tabID] === session {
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

    package func startFollowUp(
        session: AgentTabSession,
        instruction: AgentTabSession.PendingInstruction,
        launch: Launch?
    ) async {
        guard let owner = scope else { return }
        let instruction = instruction.retainingStopFence(instruction.stopFence ?? AgentRunStartStopFence(session: session))
        let originalMembership = owner.membership(of: session)
        await enqueue(owner: owner, session: session) { [self] in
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
            owner.appHooks.onObservedMCPStateChange(session)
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
        func recover(_ reason: String? = nil) {
            guard isCurrent() else { return }
            session.mcpFollowUpRunPending = false
            if owner.drafts.recoverRetiringTurn(instruction, for: session) {
                owner.appHooks.onObservedMCPStateChange(session)
                return
            }
            owner.drafts.restoreRejectedSubmission(
                session: session, draftText: turn.restorationText(for: session, draft: instruction.localDraftText ?? ""),
                attachments: [], taggedFiles: turn.tags,
                workflow: turn.workflow, workflowMutationGeneration: turn.workflowGeneration,
                message: reason ?? "Restored a queued message that could not start"
            )
            owner.appHooks.onObservedMCPStateChange(session)
        }
        guard let launch, !Task.isCancelled, !owner.isRetiring, isCurrent(), fence.permitsStart(of: session),
              !session.runState.isActive, !session.isComposerSubmissionInFlight
        else {
            recover()
            return
        }
        let row = AgentChatItem(
            id: turn.id, kind: .user, text: turn.displayText, taggedFileAttachments: turn.tags,
            sequenceIndex: session.nextSequenceIndex, workflow: turn.workflow
        )
        let rollback = owner.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: row)
        session.appendItem(row)
        let candidate = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
        let outcome = AgentRunStartOutcomeRecorder(allowsStartup: {
            !Task.isCancelled && !owner.isRetiring && isCurrent() && fence.permitsStart(of: session)
        })
        if outcome.allowsStartup() { await launch.start(session, instruction, outcome) }
        guard isCurrent() else { return }
        session.settleLocalComposerOrigin(candidate, disposition: outcome.outcome.didStart ? .retained : .rolledBack)
        if case let .startFailed(reason) = outcome.outcome {
            if let index = session.items.firstIndex(where: { $0.id == row.id }) {
                _ = session.removeItem(at: index)
            }
            owner.turnTiming.rollbackAgentTurnUserAnchor(rollback, session: session)
            recover(reason)
        }
        session.isDirty = true
        owner.presentation.bindingChanged(session)
        owner.persistence.scheduleSave(for: session)
    }

    private func restore(_ draft: String, session: AgentTabSession, owner: AgentSessionRuntimeStore.Scope, reason: String) {
        owner.drafts.restore(
            tabID: session.tabID, text: draft,
            message: "Restored local ACP follow-up after \(reason)", strategy: .prependAlways
        )
    }
}
