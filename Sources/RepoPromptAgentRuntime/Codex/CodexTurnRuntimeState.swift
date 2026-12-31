import Foundation
import RepoPromptCodexProvider
import RepoPromptDomainRuntime

/// Single storage owner for a session's Codex turn routing and fallback work.
/// The session retains this owner across coordinator calls and controller replacement;
/// it is not a second session registry, run lifecycle, or durable store. Existing
/// coordinator paths still decide when to reset, cancel, drain, or restore drafts.
///
/// MainActor isolation matches the existing coordinator/session mutation order. No
/// task is launched here and no provider, view model, or presentation is retained.
@MainActor
package final class CodexTurnRuntimeState {
    package struct PendingAuthRetryTurn: Equatable {
        /// Overlapping sends in one run can have identical text and share a controller.
        package let submissionID = UUID()
        /// Undecorated provider text, exactly as every other Codex buffer stores it.
        package var text: String
        package var attachments: [AgentFileAttachment]
        package var model: String?
        package var reasoningEffort: String?
        package var serviceTier: String?
        package var attachmentReservationID: UUID?
        package var expectedTurnID: String?
        package var auditTurnID: UUID?
        package var autoEffortApplied: Bool
        package var retryAttempted: Bool
        /// Final monitoring identity composed for the original physical dispatch, if any.
        package var monitoringDispatchID: AgentSessionLinkPromptDispatchID?
        package var monitoringDispatchContext: AgentSessionLinkDispatchContext?
        /// Accepted oversight claim from the original dispatch, retained so managed-auth replay can
        /// attach the byte-equivalent supplement without acknowledging it twice.
        package var monitoringClaim: AgentSessionLinkOutboundPromptClaim?
        package var externalInputFence: AgentDispatchFence?

        package init(
            text: String,
            attachments: [AgentFileAttachment],
            model: String?,
            reasoningEffort: String?,
            serviceTier: String?,
            attachmentReservationID: UUID?,
            expectedTurnID: String?,
            auditTurnID: UUID?,
            autoEffortApplied: Bool = false,
            retryAttempted: Bool = false,
            monitoringDispatchID: AgentSessionLinkPromptDispatchID? = nil,
            monitoringDispatchContext: AgentSessionLinkDispatchContext? = nil,
            monitoringClaim: AgentSessionLinkOutboundPromptClaim? = nil,
            externalInputFence: AgentDispatchFence? = nil
        ) {
            self.text = text
            self.attachments = attachments
            self.model = model
            self.reasoningEffort = reasoningEffort
            self.serviceTier = serviceTier
            self.attachmentReservationID = attachmentReservationID
            self.expectedTurnID = expectedTurnID
            self.auditTurnID = auditTurnID
            self.autoEffortApplied = autoEffortApplied
            self.retryAttempted = retryAttempted
            self.monitoringDispatchID = monitoringDispatchID
            self.monitoringDispatchContext = monitoringDispatchContext
            self.monitoringClaim = monitoringClaim
            self.externalInputFence = externalInputFence
        }
    }

    package typealias TurnKind = CodexTurnKind
    package typealias HookGateBindingIdentity = CodexHookGateBindingIdentity
    package typealias AuthoritativeTurnIdentity = CodexAuthoritativeTurnIdentity
    package typealias AnonymousTurnLiveness = CodexAnonymousTurnLiveness
    package typealias FallbackOrigin = CodexFallbackOrigin
    package typealias DispatchSerialGate = CodexDispatchSerialGate

    package enum FallbackReason: Equatable {
        case activeWithoutAuthoritativeIdentity
        case staleAuthoritativeIdentity
        case nonSteerableTurn(kind: TurnKind)
        case noActiveTurn(failure: CodexAppServerClient.RequestFailure)
        case expectedTurnMismatch(
            expectedTurnID: String,
            actualTurnID: String?,
            failure: CodexAppServerClient.RequestFailure
        )
        case activeTurnNotSteerable(
            turnKind: String?,
            failure: CodexAppServerClient.RequestFailure
        )
    }

    package struct FallbackSubmissionContext: Equatable {
        package let queueID: UUID
        package let providerText: String
        package let attachments: [AgentFileAttachment]
        package let taggedFileAttachments: [AgentTaggedFileAttachment]
        package let draftText: String
        package let optimisticUserItemID: UUID?
        package let origin: FallbackOrigin
        package let dispatchTicket: UInt64?
        package var stopFence: AgentRunStartStopFence?
        /// Explicit composer provenance; absent/internal contexts never inherit companion access.
        package var isLocalUserInput: Bool
        /// An explicit composer steer may neither start a new turn nor enter the fallback queue.
        package let requiredSteerTurn: AuthoritativeTurnIdentity?
        package var externalInputFence: AgentDispatchFence?

        package init(
            queueID: UUID,
            providerText: String,
            attachments: [AgentFileAttachment],
            taggedFileAttachments: [AgentTaggedFileAttachment],
            draftText: String,
            optimisticUserItemID: UUID?,
            origin: FallbackOrigin,
            dispatchTicket: UInt64?,
            stopFence: AgentRunStartStopFence? = nil,
            isLocalUserInput: Bool = false,
            requiredSteerTurn: AuthoritativeTurnIdentity? = nil,
            externalInputFence: AgentDispatchFence? = nil
        ) {
            self.queueID = queueID
            self.providerText = providerText
            self.attachments = attachments
            self.taggedFileAttachments = taggedFileAttachments
            self.draftText = draftText
            self.optimisticUserItemID = optimisticUserItemID
            self.origin = origin
            self.dispatchTicket = dispatchTicket
            self.stopFence = stopFence
            self.isLocalUserInput = isLocalUserInput
            self.requiredSteerTurn = requiredSteerTurn
            self.externalInputFence = externalInputFence
        }
    }

    package typealias FallbackBlockingTurn = CodexFallbackBlockingTurn
    package typealias PendingSteerLifecycleReconciliation = CodexPendingSteerLifecycleReconciliation
    package typealias FallbackQueueState = CodexFallbackQueueState

    package struct FallbackQueueEntry: Equatable, Identifiable {
        package let id: UUID
        package let providerText: String
        package let attachments: [AgentFileAttachment]
        package let taggedFileAttachments: [AgentTaggedFileAttachment]
        package let model: String?
        package let reasoningEffort: String?
        package let serviceTier: String?
        package var autoEffortApplied: Bool
        package let attachmentReservationID: UUID?
        package let optimisticUserItemID: UUID?
        package let draftText: String
        package let origin: FallbackOrigin
        package let fallbackReason: FallbackReason
        package let originThreadID: String
        package let originControllerInstanceID: ObjectIdentifier
        package let originControllerGeneration: UUID
        package let originRunID: UUID
        package let originRunAttemptID: UUID
        package var blockingTurn: FallbackBlockingTurn?
        package var state: FallbackQueueState
        package var monitoringDispatchContext: AgentSessionLinkDispatchContext?
        package var stopFence: AgentRunStartStopFence?
        package var externalInputFence: AgentDispatchFence?

        package init(
            id: UUID,
            providerText: String,
            attachments: [AgentFileAttachment],
            taggedFileAttachments: [AgentTaggedFileAttachment],
            model: String?,
            reasoningEffort: String?,
            serviceTier: String?,
            autoEffortApplied: Bool = false,
            attachmentReservationID: UUID?,
            optimisticUserItemID: UUID?,
            draftText: String,
            origin: FallbackOrigin,
            fallbackReason: FallbackReason,
            originThreadID: String,
            originControllerInstanceID: ObjectIdentifier,
            originControllerGeneration: UUID,
            originRunID: UUID,
            originRunAttemptID: UUID,
            blockingTurn: FallbackBlockingTurn? = nil,
            state: FallbackQueueState,
            monitoringDispatchContext: AgentSessionLinkDispatchContext? = nil,
            stopFence: AgentRunStartStopFence? = nil,
            externalInputFence: AgentDispatchFence? = nil
        ) {
            self.id = id
            self.providerText = providerText
            self.attachments = attachments
            self.taggedFileAttachments = taggedFileAttachments
            self.model = model
            self.reasoningEffort = reasoningEffort
            self.serviceTier = serviceTier
            self.autoEffortApplied = autoEffortApplied
            self.attachmentReservationID = attachmentReservationID
            self.optimisticUserItemID = optimisticUserItemID
            self.draftText = draftText
            self.origin = origin
            self.fallbackReason = fallbackReason
            self.originThreadID = originThreadID
            self.originControllerInstanceID = originControllerInstanceID
            self.originControllerGeneration = originControllerGeneration
            self.originRunID = originRunID
            self.originRunAttemptID = originRunAttemptID
            self.blockingTurn = blockingTurn
            self.state = state
            self.monitoringDispatchContext = monitoringDispatchContext
            self.stopFence = stopFence
            self.externalInputFence = externalInputFence
        }

        package func rebindingControllerLineage(
            controllerInstanceID: ObjectIdentifier,
            controllerGeneration: UUID,
            runID: UUID
        ) -> Self {
            Self(
                id: id,
                providerText: providerText,
                attachments: attachments,
                taggedFileAttachments: taggedFileAttachments,
                model: model,
                reasoningEffort: reasoningEffort,
                serviceTier: serviceTier,
                autoEffortApplied: autoEffortApplied,
                attachmentReservationID: attachmentReservationID,
                optimisticUserItemID: optimisticUserItemID,
                draftText: draftText,
                origin: origin,
                fallbackReason: fallbackReason,
                originThreadID: originThreadID,
                originControllerInstanceID: controllerInstanceID,
                originControllerGeneration: controllerGeneration,
                originRunID: runID,
                originRunAttemptID: originRunAttemptID,
                blockingTurn: blockingTurn,
                state: state,
                monitoringDispatchContext: monitoringDispatchContext,
                stopFence: stopFence,
                externalInputFence: externalInputFence
            )
        }
    }

    package struct CompactionReconnect {
        package let threadID: String
        package let attemptID: UUID?

        package init(threadID: String, attemptID: UUID?) {
            self.threadID = threadID
            self.attemptID = attemptID
        }
    }

    package var compactionReconnect: CompactionReconnect?
    package var pendingTurnKind: TurnKind?
    package var pendingAuthRetryTurn: PendingAuthRetryTurn?
    package var authoritativeActiveTurn: AuthoritativeTurnIdentity?
    package var anonymousActiveTurn: AnonymousTurnLiveness?
    package var routingObservedTurnID: String?
    package var pendingSteerLifecycleReconciliation: PendingSteerLifecycleReconciliation?
    package var fallbackQueue: [FallbackQueueEntry] = [] {
        didSet { onMonitorObservationInputsChanged?() }
    }

    package var fallbackDispatchInFlight: FallbackQueueEntry? {
        didSet { onMonitorObservationInputsChanged?() }
    }

    /// Bridges queued follow-ups to a hook-gate owner's turn for as long as that turn has no
    /// settled identity of its own. Whichever of the accepted `turn/start` receipt or the
    /// lifecycle start arrives first supplies the value — they race, and the queue has to be
    /// bound by then either way. It is transient by design: the turn's terminal event either
    /// upgrades it to the identity-derived blocker or resolves the queue outright.
    package var fallbackHookGateOwnerBlocker: FallbackBlockingTurn?
    package var fallbackPumpTask: Task<Void, Never>? {
        didSet { onMonitorObservationInputsChanged?() }
    }

    package var fallbackSuccessorRetryTask: Task<Void, Never>?
    package var fallbackSuccessorDispatchTask: Task<Void, Never>?
    package let dispatchSerialGate = DispatchSerialGate()

    /// Weakly bridged by the session to its existing oversight observation channel.
    /// Fires with the same write semantics as the retired session stored properties.
    package var onMonitorObservationInputsChanged: (() -> Void)?

    package init() {}
}
