import Foundation
import RepoPromptAgentRuntime

extension AgentWindowSessionActions {
    static func live(_ identity: AgentSessionRuntimeStore.WriterIdentity, tabID: UUID) -> Self? {
        let evidence = AgentSessionCarrierResolver.capture(
            windows: WindowStatesManager.shared.allWindows, sessionIDs: [identity.sessionID], includeRuntimeOwners: true
        )
        if let owner = evidence.presenter(
            sessionID: identity.sessionID, workspaceID: identity.workspaceID, tabID: tabID
        ), owner.writer.identity == identity {
            return Self(
                submit: { text in
                    await owner.submitHumanTurn(text, draftOrigin: .peerWindow)
                },
                stop: {
                    await owner.cancelHumanRun()
                },
                reveal: {
                    _ = await AppDeepLinkRouter.shared.route(agentSession: .init(
                        windowID: owner.location.window.windowID, workspaceID: identity.workspaceID,
                        tabID: tabID, sessionID: identity.sessionID
                    ))
                }
            )
        }
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
                  sessionID: identity.sessionID, expectedWorkspaceID: identity.workspaceID
              ),
              writer.identity == identity,
              writer.binding.tabID == tabID,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: identity.sessionID),
              let host = writer.currentCanonicalHost,
              host.workspaceActivation?.retainedCarrierSessionID == identity.sessionID
        else { return nil }
        return Self(
            submit: { text in
                guard case let .unique(current) = AgentSessionRuntimeStore.shared.resolveWriter(
                          sessionID: identity.sessionID, expectedWorkspaceID: identity.workspaceID
                      ),
                      current.identity == identity,
                      let currentHost = current.currentCanonicalHost,
                      currentHost === host
                else {
                    return .blocked(message: "Session ownership changed. Reopen the chat before sending.")
                }
                switch await AgentHeadlessHumanTurnRunner.submit(text: text, writer: current, host: currentHost) {
                case .submitted:
                    return .submitted
                case let .blocked(message):
                    return .blocked(message: message)
                }
            },
            stop: {
                guard case let .unique(current) = AgentSessionRuntimeStore.shared.resolveWriter(
                          sessionID: identity.sessionID, expectedWorkspaceID: identity.workspaceID
                      ),
                      current.identity == identity,
                      let currentHost = current.currentCanonicalHost,
                      currentHost === host
                else { return false }
                return await AgentHeadlessHumanTurnRunner.cancelRun(writer: current, host: currentHost)
            },
            reveal: nil
        )
    }
}

@MainActor
enum AgentSharedSessionRouter {
    static func routeIfEligible(
        window: WindowState,
        route: AgentSessionDeepLinkRoute,
        workspace: WorkspaceModel,
        departureWorkspaceID: UUID?,
        canReadRunningTranscript: Bool,
        canNavigate: () -> Bool
    ) async -> AgentSessionRouteResult? {
        let vm = window.agentModeViewModel
        if departureWorkspaceID == route.workspaceID {
            if let adoption = vm.workspaceAdoption, adoption.result == nil {
                _ = await vm.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: route.workspaceID)
            }
            guard canNavigate(), window.workspaceManager.activeWorkspaceID == route.workspaceID else {
                return .workspaceUnavailable
            }
            if AgentWindowSessionProjection.canPresent(vm, tabID: route.tabID, expectedSessionID: route.sessionID) {
                window.focusWindowIfPossible()
                if window.promptManager.activeComposeTabID != route.tabID {
                    await window.promptManager.switchComposeTab(route.tabID)
                } else if vm.ui.sharedSession.current?.tabID != route.tabID {
                    _ = vm.presentSharedSessionIfNeeded(tabID: route.tabID)
                }
                if vm.ui.sharedSession.current?.tabID == route.tabID {
                    window.finishAgentRoutePresentation(route)
                    return .routed
                }
                return .tabUnavailable
            }
        }
        if canReadRunningTranscript, route.interactionID == nil,
           vm.presentRunningSessionTranscript(tabID: route.tabID, expectedSessionID: route.sessionID, in: workspace)
        {
            window.focusWindowIfPossible()
            return .routed
        }
        return nil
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

    func cancelHumanRun() async -> Bool {
        let vm = location.window.agentModeViewModel
        guard !Task.isCancelled, SessionAdminWindows.isCurrent(self) else { return false }
        let target = vm.makeRunCancelTarget(tabID: session.tabID, session: session)
        return await vm.cancelAgentRun(target: target, completion: .terminalPublished)
    }
}
