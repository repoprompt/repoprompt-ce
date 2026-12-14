import Foundation
import RepoPromptAgentRuntime

extension AgentWindowSessionActions {
    static func live(_ identity: AgentSessionRuntimeStore.WriterIdentity, tabID: UUID) -> Self? {
        let evidence = AgentSessionCarrierResolver.capture(
            windows: WindowStatesManager.shared.allWindows, sessionIDs: [identity.sessionID], includeRuntimeOwners: true
        )
        guard let owner = evidence.presenter(
            sessionID: identity.sessionID, workspaceID: identity.workspaceID, tabID: tabID
        ), owner.writer.identity == identity else { return nil }
        return Self(submit: { text in
            await owner.submitHumanTurn(text, draftOrigin: .peerWindow)
        }, reveal: {
            _ = await AppDeepLinkRouter.shared.route(agentSession: .init(
                windowID: owner.location.window.windowID, workspaceID: identity.workspaceID,
                tabID: tabID, sessionID: identity.sessionID
            ))
        })
    }
}

extension AgentSessionCarrierResolver.RuntimeOwner {
    /// Entry shared by Command Center and sibling windows. The existing composer
    /// transaction performs admission and owns the claim through acknowledgement.
    func submitHumanTurn(
        _ text: String, draftOrigin: AgentComposerSubmitAttempt.DraftOrigin
    ) async -> AgentModeViewModel.UserTurnSubmissionResult {
        let vm = location.window.agentModeViewModel
        guard !Task.isCancelled, SessionAdminWindows.isCurrent(self),
              let target = vm.makeComposerSubmitTarget(tabID: session.tabID, session: session),
              target.route == .existingAgentSession
        else {
            return .blocked(message: "The session changed before Send.")
        }
        return await vm.submitUserTurnCreatingSessionIfNeeded(
            text: text, target: target, draftOrigin: draftOrigin, createAndActivateSessionTab: { nil }
        )
    }
}
