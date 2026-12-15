import CryptoKit
import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Request-local composition evidence, not a persisted preview or a second admission owner.
struct AgentProviderSwitchSendPreparation {
    let command: AgentSessionRuntimeStore.Command
    let binding: AgentSessionRestorationBindingToken?
    private(set) var handoff: AgentPendingHandoffState
    let agent: AgentProviderKind
    let model: String
    let rawInput: String
    let augmentedInput: String
    let initialThreadInput: String
    let instructions: [String]
    let inputAlreadyIncludesSupplement: Bool
    let historyToolAllowed: Bool
    let computerUseArmed: Bool
    let catalogWindow: Int?
    let composerAttemptID: UUID?
    let autoWakeID: UUID?
    let stopFence: AgentRunStartStopFence
    var acceptedInputID: UUID?
    var taggedFileFailures: [AgentSessionProviderInputRuntime.ExplicitFileFailure] = []
    var inputSources: [AgentSessionProviderInputRuntime.WorkspaceSource] = []
    var pendingOverseerMessageBytes: Int = 0

    @MainActor
    func validateInputSources() async -> Bool {
        guard command.isCurrent, inputSources.allSatisfy({ $0.isCurrent() }) else { return false }
        for source in inputSources {
            guard await source.validate(), command.isCurrent, inputSources.allSatisfy({ $0.isCurrent() }) else { return false }
        }
        return true
    }

    @MainActor
    func accepting(_ itemID: UUID, session: AgentTabSession) -> Self {
        var copy = self
        copy.acceptedInputID = itemID
        if command.isCurrent, command.writer.session === session,
           session.currentRestorationBindingToken == binding, session.pendingHandoff == handoff
        {
            copy.handoff.providerSwitchDispatch = copy.physicalDispatch
            session.pendingHandoff.providerSwitchDispatch = copy.handoff.providerSwitchDispatch
        }
        return copy
    }

    @MainActor
    var physicalDispatch: AgentProviderSwitchPhysicalDispatch {
        .init(
            dispatchID: nil,
            binding: binding,
            admission: .init(self),
            acceptedInputID: acceptedInputID,
            composerAttemptID: composerAttemptID,
            autoWakeID: autoWakeID,
            stopFence: stopFence,
            runOwnership: nil,
            runID: nil
        )
    }
}

extension AgentProviderSwitchAdmissionEvidence {
    @MainActor
    init(_ preparation: AgentProviderSwitchSendPreparation) {
        self.init(
            writerIdentity: preparation.command.writer.identity,
            agent: preparation.agent,
            model: preparation.model,
            catalogWindow: preparation.catalogWindow,
            computerUseArmed: preparation.computerUseArmed,
            historyToolAllowed: preparation.historyToolAllowed,
            inputAlreadyIncludesSupplement: preparation.inputAlreadyIncludesSupplement,
            instructionsDigest: Self.digest(preparation.instructions)
        )
    }
}
