import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Busy ACP sends each require a separate turn. The session owns their FIFO and
/// its drain, independently of in-turn instructions and local draft recovery.
package struct AgentDirectSendQueue {
    package struct Input {
        package let endpoint: DomainAgentSessionLinkEndpointIdentity
        package let text: String
        package let metadata: AgentExternalInputMetadata
        fileprivate let writer: AgentSessionRuntimeStore.WriterReceipt
        fileprivate let stop: AgentRunStartStopFence
        fileprivate let provider: AgentProviderKind
        fileprivate let routeIsCurrent: AgentDispatchCondition
    }

    fileprivate struct Entry {
        let input: Input
        weak var submitter: (any AgentSessionScopeAppDelegate)?
        weak var scope: AgentSessionRuntimeStore.Scope?
    }

    fileprivate var waiting: [Entry] = []
    fileprivate var draining = false

    var hasPending: Bool {
        draining || !waiting.isEmpty
    }

    fileprivate var isFull: Bool {
        waiting.count >= 8
    }
}

package extension AgentTabSession {
    var hasPendingDirectSends: Bool {
        directSends.hasPending
    }

    func permitsDirectSend(_ input: AgentDirectSendQueue.Input) -> Bool {
        selectedAgent == input.provider && input.stop.permitsQueuedDelivery(to: self)
            && input.writer.disposition(for: self) == .current && input.routeIsCurrent()
    }

    func enqueueDirectSend(
        _ text: String, metadata: AgentExternalInputMetadata, endpoint: DomainAgentSessionLinkEndpointIdentity,
        command: AgentSessionRuntimeStore.Command,
        routeIsCurrent: @escaping AgentDispatchCondition
    ) -> Bool {
        guard command.writer.session === self, !directSends.isFull, command.isCurrent, routeIsCurrent(),
              selectedAgent.acpProviderID != nil, activeAgentSessionID == endpoint.sessionID,
              tabID == endpoint.tabID, command.identity.workspaceID == endpoint.workspaceID,
              let submitter = command.writer.scope.appDelegate,
              let writer = AgentSessionRuntimeStore.WriterReceipt(command) else { return false }
        let input = AgentDirectSendQueue.Input(
            endpoint: endpoint, text: text, metadata: metadata, writer: writer,
            stop: AgentRunStartStopFence(session: self), provider: selectedAgent, routeIsCurrent: routeIsCurrent
        )
        let wasIdle = !hasPendingDirectSends
        directSends.waiting.append(.init(input: input, submitter: submitter, scope: command.writer.scope))
        if wasIdle {
            noteMonitorObservationInputsChanged()
        } else {
            scheduleDirectSendIfReady()
        }
        return true
    }

    internal func withdrawDirectSends() {
        guard !directSends.waiting.isEmpty else { return }
        directSends.waiting.removeAll()
        noteMonitorObservationInputsChanged()
    }

    private var canDrainDirectSends: Bool {
        guard !runState.isActive, !terminalCommitInProgress, activeRunOwnership == nil,
              !oversight.pendingAutoWakeOwnsTransportBoundary else { return false }
        let snapshot = AgentSessionLinkDeliveryReadiness.snapshot(
            session: self, endpointMatchesGrant: true, isClosing: false,
            ignoresProviderSwitchStalenessAfterAcceptance: true, drainingDirectSend: true
        )
        return !AgentSessionLinkDeliveryReadiness.hasPendingWork(snapshot)
    }

    internal func scheduleDirectSendIfReady() {
        guard !directSends.draining, !directSends.waiting.isEmpty, canDrainDirectSends else { return }
        guard let owner = directSends.waiting.first?.scope else {
            withdrawDirectSends()
            return
        }
        directSends.draining = true
        // Let a reserved composer successor go first. Join the producer through the
        // owning scope, including when teardown starts during persistence.
        owner.retainMessageEffect(for: self) { [self] in
            defer {
                directSends.draining = false
                noteMonitorObservationInputsChanged()
            }
            while !directSends.waiting.isEmpty, canDrainDirectSends {
                // Never retry an indeterminate provider write.
                let entry = directSends.waiting.removeFirst()
                guard entry.scope === owner, let submitter = entry.submitter,
                      submitter === owner.appDelegate, permitsDirectSend(entry.input) else { continue }
                await submitter.submitDirectFollowUp(entry.input, to: self)
            }
        }
    }

    func directSendAdmission(
        route: AgentSessionLinkManagedSteerRoute?, direct: Bool, draining: Bool = false
    ) -> AgentSessionLinkSteerAdmission {
        let readiness = AgentSessionLinkDeliveryReadiness.snapshot(
            session: self, endpointMatchesGrant: true, isClosing: false, drainingDirectSend: draining
        )
        let admission = AgentSessionLinkSteerAdmission.evaluate(
            readiness: readiness, runStateIsActive: runState.isActive, pendingPromptExists: false, route: route
        )
        guard direct, !draining, hasPendingDirectSends, selectedAgent.acpProviderID != nil else { return admission }
        // A queued answer cannot run until the instruction wait ends.
        if runState == .waitingForUser || directSends.isFull { return .blocked(.targetBusy) }
        // The queue itself and the head's composer claim are expected while saving.
        guard admission == .blocked(.targetBusy), !readiness.stopInProgress,
              !readiness.isChangingExecutionLocation, !readiness.isPreparingInitialWorktree else { return admission }
        return .steer(.acpQueued)
    }
}
