import Foundation
import RepoPromptAIContracts

/// Value input captured by the session host for one ACP dispatch. Request assembly cannot
/// read a different tab or a later mutation of the session while provider work suspends.
/// This is not admission authority: binding, attempt and cancellation fences remain with
/// the existing run service/runners. Steering captures a fresh value for each dispatch.
package struct AgentACPRunInput {
    package let agent: AgentProviderKind
    package let selectedModelRaw: String
    package let providerSessionID: String?
    package let taskLabelKind: AgentTaskLabelKind?
    package let modelParameterSelections: [ACPModelParameterSelection]

    package init(
        agent: AgentProviderKind,
        selectedModelRaw: String,
        providerSessionID: String?,
        taskLabelKind: AgentTaskLabelKind?,
        modelParameterSelections: [ACPModelParameterSelection]
    ) {
        self.agent = agent
        self.selectedModelRaw = selectedModelRaw
        self.providerSessionID = providerSessionID
        self.taskLabelKind = taskLabelKind
        self.modelParameterSelections = modelParameterSelections
    }
}

/// Exact carrier identity used by the archive transaction and its presentation subscribers.
package struct AgentSessionLaneArchiveTarget: Hashable {
    package let workspaceID: UUID
    package let tabID: UUID
    package let sessionID: UUID

    package init(workspaceID: UUID, tabID: UUID, sessionID: UUID) {
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.sessionID = sessionID
    }
}

/// Why a live session is being removed from a runtime scope during host drain.
package enum AgentSessionRemovalReason: Equatable {
    case archive
    case deletion
}

/// Dispatch and cleanup both consult live session state on the main actor.
package typealias AgentSessionDispatch<Result> = @MainActor () -> Result
package typealias AgentDispatchCondition = AgentSessionDispatch<Bool>

/// Ephemeral proof over existing command and resource authorities, not another admission store.
package final class AgentProviderInputAdmission: Equatable, Sendable {
    package let isCurrent: AgentDispatchCondition
    package let ownsCleanup: AgentDispatchCondition
    package let externalInputFence: AgentDispatchFence?

    package init(
        isCurrent: @escaping AgentDispatchCondition,
        ownsCleanup: @escaping AgentDispatchCondition,
        externalInputFence: AgentDispatchFence? = nil
    ) {
        self.isCurrent = isCurrent
        self.ownsCleanup = ownsCleanup
        self.externalInputFence = externalInputFence
    }

    package nonisolated static func == (lhs: AgentProviderInputAdmission, rhs: AgentProviderInputAdmission) -> Bool {
        lhs === rhs
    }
}

/// The deletion owner's current disposition for a live session identity.
package enum AgentSessionDeletionStatus: Equatable {
    case live
    case deleting
    case deleted
}

/// Narrow runtime contract for an in-flight composer submit cancellation held on a session.
@MainActor
package protocol AgentComposerStartCancelling: AnyObject {
    var attemptID: UUID { get }
    var isWithdrawn: Bool { get }
    var isFinalized: Bool { get }
    var allowsActiveRunStopClassification: Bool { get }
    func runAttemptBegan(on session: AgentTabSession)
    func canWithdraw(on session: AgentTabSession) -> Bool
}
