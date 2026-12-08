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

/// Ephemeral proof over existing command and resource authorities, not another admission store.
package final class AgentProviderInputAdmission: Equatable {
    package let isCurrent: @MainActor () -> Bool
    package let ownsCleanup: @MainActor () -> Bool

    package init(
        isCurrent: @escaping @MainActor () -> Bool,
        ownsCleanup: @escaping @MainActor () -> Bool
    ) {
        self.isCurrent = isCurrent
        self.ownsCleanup = ownsCleanup
    }

    package nonisolated static func == (lhs: AgentProviderInputAdmission, rhs: AgentProviderInputAdmission) -> Bool {
        lhs === rhs
    }
}

/// Process-wide deletion fence read by runtime stores and persistence without coupling
/// `RepoPromptAgentRuntime` to `AgentSessionDeletionRegistry`.
@MainActor
package enum AgentSessionDeletionFence {
    package static var isPermanentlyDeleted: ((UUID) -> Bool)?
    package static var isDeletionInProgress: ((UUID) -> Bool)?

    package static func blocksSession(_ sessionID: UUID) -> Bool {
        (isDeletionInProgress?(sessionID) ?? false) || (isPermanentlyDeleted?(sessionID) ?? false)
    }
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
