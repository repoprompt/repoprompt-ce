import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

/// Pure value-type binding and restoration readiness state for a tab session.
package struct AgentTabSessionRestorationState: Equatable {
    package static let loadingAdmissionFailureMessage = "Wait for this session to finish loading."

    package var persistentSessionBindingIdentity: AgentPersistentSessionBindingIdentity?
    package var bindingTransitionGeneration: UInt64 = 0
    package var bindingTransitionInProgress = false
    package var authoritativeHydratedBinding: AgentPersistentSessionBindingIdentity?
    package var authoritativeHydratedBindingTransitionGeneration: UInt64?
    package var restorationReadiness: AgentSessionRestorationReadiness = .unbound

    package init() {}

    package var currentBindingToken: AgentSessionRestorationBindingToken? {
        guard let persistentSessionBindingIdentity else { return nil }
        return AgentSessionRestorationBindingToken(
            bindingIdentity: persistentSessionBindingIdentity,
            bindingTransitionGeneration: bindingTransitionGeneration
        )
    }

    package var qualifiedReadiness: AgentSessionRestorationReadiness {
        guard let current = currentBindingToken else { return .unbound }
        guard restorationReadiness.bindingToken == current else { return .pending(current) }
        return restorationReadiness
    }

    package func permitsBoundOperationAndSave(isAwaitingWorkspaceAdoption: Bool) -> Bool {
        !bindingTransitionInProgress && !isAwaitingWorkspaceAdoption
            && qualifiedReadiness.permitsBoundOperationAndSave
    }

    package var restorationAdmissionFailureMessage: String? {
        guard !bindingTransitionInProgress else { return Self.loadingAdmissionFailureMessage }
        return qualifiedReadiness.operationAdmissionFailureMessage
    }

    package mutating func markHydrated(hasLoadedPersistedState: Bool) {
        guard hasLoadedPersistedState, !bindingTransitionInProgress else { return }
        authoritativeHydratedBinding = persistentSessionBindingIdentity
        authoritativeHydratedBindingTransitionGeneration = bindingTransitionGeneration
    }

    package mutating func clearHydration() {
        authoritativeHydratedBinding = nil
        authoritativeHydratedBindingTransitionGeneration = nil
    }

    /// Returns the new readiness to apply when remapping an earned proof across a single refused
    /// transition, or `nil` when the proof does not qualify.
    package func remappedReadinessAfterRefusedTransition(
        _ previousReadiness: AgentSessionRestorationReadiness
    ) -> AgentSessionRestorationReadiness? {
        guard !bindingTransitionInProgress,
              restorationReadiness == .unbound,
              case let .authoritative(previous, source) = previousReadiness,
              let current = currentBindingToken,
              previous.bindingIdentity == current.bindingIdentity,
              previous.bindingTransitionGeneration &+ 1 == current.bindingTransitionGeneration
        else { return nil }
        return .authoritative(current, source)
    }
}

/// Volatile revision tracking for ACP model parameter selections, separate from durable values
/// so stale asynchronous rollbacks cannot overwrite a newer selection (including normalized no-ops).
package struct AgentACPModelParameterSelectionTracker: Equatable {
    package var selections: [ACPModelParameterSelection] = [] {
        didSet {
            let oldByIdentity = Self.selectionsByIdentity(oldValue)
            let newByIdentity = Self.selectionsByIdentity(selections)
            for identity in Set(oldByIdentity.keys).union(newByIdentity.keys)
                where oldByIdentity[identity] != newByIdentity[identity]
            {
                advanceRevision(for: identity)
            }
        }
    }

    private var revisionByIdentity: [ACPModelParameterIdentity: UInt64] = [:]
    private var nextRevision: UInt64 = 0

    package init(selections: [ACPModelParameterSelection] = []) {
        self.selections = selections
    }

    package mutating func recordAcceptedWrite(_ selections: [ACPModelParameterSelection]) {
        for selection in ACPModelParameterSelection.normalized(selections) {
            advanceRevision(for: selection.identity)
        }
    }

    package func revision(for identity: ACPModelParameterIdentity) -> UInt64 {
        revisionByIdentity[identity] ?? 0
    }

    private mutating func advanceRevision(for identity: ACPModelParameterIdentity) {
        nextRevision &+= 1
        revisionByIdentity[identity] = nextRevision
    }

    private static func selectionsByIdentity(
        _ selections: [ACPModelParameterSelection]
    ) -> [ACPModelParameterIdentity: ACPModelParameterSelection] {
        selections.reduce(into: [ACPModelParameterIdentity: ACPModelParameterSelection]()) { result, selection in
            result[selection.identity] = selection
        }
    }
}

/// Durable origin workflow and latest run-start metadata for a session.
package struct AgentSessionRunMetadata: Equatable {
    package var originWorkflowID: String?
    package var originWorkflowDisplayName: String?
    package var lastRunStartedAt: Date?

    package init(
        originWorkflowID: String? = nil,
        originWorkflowDisplayName: String? = nil,
        lastRunStartedAt: Date? = nil
    ) {
        self.originWorkflowID = originWorkflowID
        self.originWorkflowDisplayName = originWorkflowDisplayName
        self.lastRunStartedAt = lastRunStartedAt
    }

    @discardableResult
    package mutating func recordIfAccepted(
        wasActiveBeforeStart: Bool,
        dispatchAccepted: Bool,
        workflow: AgentWorkflowDefinition?,
        startedAt: Date
    ) -> Bool {
        guard !wasActiveBeforeStart, dispatchAccepted else { return false }
        return recordAccepted(workflow: workflow, startedAt: startedAt)
    }

    @discardableResult
    package mutating func recordAccepted(
        workflow: AgentWorkflowDefinition?,
        startedAt: Date = Date()
    ) -> Bool {
        let previous = self
        if lastRunStartedAt == nil, let workflow {
            originWorkflowID = workflow.id
            originWorkflowDisplayName = workflow.displayName
        }
        lastRunStartedAt = startedAt
        return previous != self
    }
}

/// An ACP fallback handed to the scheduled-start task but not yet accepted by a provider.
/// Stop owns every queued local recovery payload until that start is accepted or withdrawn.
package struct AgentScheduledACPFollowUp {
    package struct QueuedInstruction {
        package let instruction: AgentRunPendingInstruction
        package let stopFence: AgentRunStartStopFence

        package init(instruction: AgentRunPendingInstruction, stopFence: AgentRunStartStopFence) {
            self.instruction = instruction
            self.stopFence = stopFence
        }
    }

    package let id: UUID
    package internal(set) var instruction: AgentRunPendingInstruction
    package let stopFence: AgentRunStartStopFence
    package var queuedInstructions: [QueuedInstruction]
    package var initialDelivery: AgentACPSteeringAttemptLedger.InitialDelivery?

    package init(
        id: UUID,
        instruction: AgentRunPendingInstruction,
        stopFence: AgentRunStartStopFence,
        queuedInstructions: [QueuedInstruction] = []
    ) {
        self.id = id
        self.instruction = instruction
        self.stopFence = stopFence
        self.queuedInstructions = queuedInstructions
    }
}

/// One installed Claude steering queue drain. Its identity survives cancellation so an old
/// continuation cannot clear or recover work belonging to a replacement flush.
package struct AgentClaudeSteeringFlushTask {
    package let id: UUID
    package let task: Task<Void, Never>

    package init(id: UUID, task: Task<Void, Never>) {
        self.id = id
        self.task = task
    }

    package func cancel() {
        task.cancel()
    }
}

/// Managed steering metadata for serialized live ACP steering.
package struct AgentACPSteeringManagedContext {
    package let liveness: AgentSessionLinkSendLivenessProbe?
    package let sink: AgentSessionLinkManagedSteerSink
    package let attributedItemID: UUID
    package let endpoint: DomainAgentSessionLinkEndpointIdentity
    package let attribution: AgentCrossSessionAttribution?

    package init(
        sink: AgentSessionLinkManagedSteerSink,
        attributedItemID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        attribution: AgentCrossSessionAttribution?,
        liveness: AgentSessionLinkSendLivenessProbe? = nil
    ) {
        self.sink = sink
        self.liveness = liveness
        self.attributedItemID = attributedItemID
        self.endpoint = endpoint
        self.attribution = attribution
    }

    package init(
        sink: AgentSessionLinkManagedSteerSink,
        attributedItemID: UUID,
        candidate: AgentSessionLinkEndpointCandidate,
        attribution: AgentCrossSessionAttribution,
        liveness: AgentSessionLinkSendLivenessProbe? = nil
    ) {
        self.init(
            sink: sink, attributedItemID: attributedItemID,
            endpoint: candidate.domainEndpoint, attribution: attribution, liveness: liveness
        )
    }
}

package enum AgentSourceItemPayloadUpdate {
    case rebuildFromSource
    case preserveSurvivingPayloads
    case preserveUnchangedRows
}

package enum AgentSilentItemReplacementReason: String {
    case persistedSessionHydration
    case pendingToolFinalizationRepair
    case retentionCompaction
    case codexCommandStatusReconciliation
    case routeActivation
    case clearedChat
    case stressHarnessReset
    case testOverride
}
