import AppKit
import Foundation
import RepoPromptAgentRuntime

struct AgentReconnectAction {
    static let title = "Reconnect Agent"
    static let help = "Disconnect this idle agent. Your next message starts a new process and resumes the conversation where supported."
    let isEnabled: Bool
    let reconnect: @MainActor () async -> Bool

    @MainActor
    func perform() {
        guard isEnabled else { return }
        Task { if await !reconnect() { NSSound.beep() } }
    }

    @MainActor
    static func claimProviderLifecycleMutation(
        in viewModel: AgentModeViewModel,
        session: AgentTabSession,
        allowsPendingStartWithdrawal: Bool
    ) -> AgentSessionComposerSubmitClaim? {
        guard let target = viewModel.makeComposerSubmitTarget(tabID: session.tabID, session: session) else { return nil }
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: session.draftText
        )
        guard case let .claimed(claim) = viewModel.claimComposerSubmitAttempt(
            attempt,
            requireActiveTabOwnership: false,
            allowsPendingStartWithdrawal: allowsPendingStartWithdrawal
        ) else { return nil }
        return claim
    }

    /// Resolve lazily at menu opening; a background row must never address the focused tab.
    @MainActor
    static func resolve(
        in viewModel: AgentModeViewModel,
        tabID: UUID,
        sessionID: UUID,
        workspaceID: UUID,
        presentationCurrent: @escaping @MainActor () -> Bool
    ) -> AgentReconnectAction? {
        guard !viewModel.hasDetachedClosingPresentation, !viewModel.hasPreparedForWindowClose,
              !viewModel.workspaceSwitchInFlight,
              let command = try? viewModel.runtimeCommand(sessionID: sessionID),
              command.identity.workspaceID == workspaceID, command.writer.session.tabID == tabID,
              let target = AgentModeReconnectRuntime.Target(command),
              let execution = command.writer.scope.execution else { return nil }
        let enabled = AgentModeReconnectRuntime.canReconnect(target, command: command, runService: execution)
        return AgentReconnectAction(isEnabled: enabled) { [weak viewModel] in
            guard enabled, let viewModel, presentationCurrent(),
                  let command = try? viewModel.runtimeCommand(sessionID: sessionID),
                  let execution = command.writer.scope.execution,
                  AgentModeReconnectRuntime.canReconnect(target, command: command, runService: execution),
                  let claim = claimProviderLifecycleMutation(
                      in: viewModel, session: command.writer.session, allowsPendingStartWithdrawal: false
                  )
            else { return false }
            defer { viewModel.releaseComposerSubmitClaim(claim) }
            return await AgentModeReconnectRuntime.reconnect(target, runService: execution, claim: claim) {
                presentationCurrent() && !viewModel.hasDetachedClosingPresentation && !viewModel.hasPreparedForWindowClose
                    && !viewModel.workspaceSwitchInFlight && viewModel.runtimeSessionStore === claim.scope
                    && viewModel.workspaceManager?.activeWorkspaceID == workspaceID
                    && viewModel.explicitActiveSessionID(for: tabID) == sessionID
            }
        }
    }
}
