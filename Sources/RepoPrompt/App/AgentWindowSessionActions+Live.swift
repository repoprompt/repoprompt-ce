import Foundation
import RepoPromptAgentRuntime

extension AgentWindowSessionActions {
    static func live(_ identity: AgentSessionRuntimeStore.WriterIdentity, tabID: UUID) -> Self? {
        let evidence = AgentSessionCarrierResolver.capture(
            windows: WindowStatesManager.shared.allWindows, sessionIDs: [identity.sessionID], includeRuntimeOwners: true
        )
        guard evidence.agrees(sessionID: identity.sessionID, workspaceID: identity.workspaceID),
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: identity.sessionID)
        else { return nil }
        if let owner = evidence.presenter(
            sessionID: identity.sessionID, workspaceID: identity.workspaceID, tabID: tabID
        ), owner.writer.identity == identity {
            return Self(
                submit: { text, peerInput in
                    guard peerInput?.isCurrent(for: owner.session) != false else { return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage) }
                    return await owner.submitHumanTurn(text, draftOrigin: .peerWindow, peerInput: peerInput)
                },
                stop: { target in
                    await owner.cancelHumanRun(target: target)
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
            writer.binding.tabID == tabID, writer.hasDetachedCanonicalHost,
            let host = writer.currentCanonicalHost,
            host.workspaceActivation?.retainedCarrierSessionID == identity.sessionID
        else { return nil }
        return Self(
            submit: { text, peerInput in
                guard case let .unique(current) = AgentSessionRuntimeStore.shared.resolveWriter(
                    sessionID: identity.sessionID, expectedWorkspaceID: identity.workspaceID
                ),
                    current.identity == identity,
                    let currentHost = current.currentCanonicalHost,
                    currentHost === host
                else {
                    return .blocked(message: "Session ownership changed. Reopen the chat before sending.")
                }
                switch await AgentHeadlessHumanTurnRunner.submit(
                    text: text, writer: current, host: currentHost, peerInput: peerInput
                ) {
                case .submitted:
                    return .submitted
                case let .blocked(message):
                    return .blocked(message: message)
                }
            },
            stop: { target in
                guard case let .unique(current) = AgentSessionRuntimeStore.shared.resolveWriter(
                    sessionID: identity.sessionID, expectedWorkspaceID: identity.workspaceID
                ),
                    current.identity == identity,
                    let currentHost = current.currentCanonicalHost,
                    currentHost === host
                else { return false }
                return await AgentHeadlessHumanTurnRunner.cancelRun(target: target, writer: current, host: currentHost)
            },
            reveal: nil
        )
    }
}

@MainActor
enum AgentSharedSessionRouter {
    static func route(
        window: WindowState, route: AgentSessionDeepLinkRoute,
        validatedWorkspace: WorkspaceModel, canReadRunningTranscript: Bool
    ) async -> AgentSessionRouteResult {
        let workspaceManager = window.workspaceManager
        let departure = workspaceManager.activeWorkspaceID
        func canNavigate() -> Bool {
            !Task.isCancelled && !window.isClosing && !window.hasUnfinishedRestoreExecution && workspaceManager.isInitialized
                && !workspaceManager.isSwitchingWorkspace && workspaceManager.activeWorkspaceSwitch == nil
        }
        guard canNavigate(), validatedWorkspace.id == route.workspaceID else { return .workspaceUnavailable }
        let workspace = departure == route.workspaceID ? workspaceManager.activeWorkspace : validatedWorkspace
        guard let workspace, workspace.id == route.workspaceID,
              !workspace.composeTabsDecodeWasLossy else { return .workspaceUnavailable }
        guard AppDeepLinkRouter.containsAgentDeepLinkTab(route.tabID, in: workspace) else { return .tabUnavailable }

        if let shared = await routeIfEligible(
            window: window, route: route, workspace: workspace, departureWorkspaceID: departure,
            canReadRunningTranscript: canReadRunningTranscript, canNavigate: canNavigate
        ) { return shared }

        window.focusWindowIfPossible()
        guard canNavigate(), workspaceManager.activeWorkspaceID == departure else { return .workspaceUnavailable }
        if departure != route.workspaceID {
            let switchResult = await window.requestAgentDeepLinkWorkspaceSwitch(to: workspace)
            if !switchResult.didSwitch {
                return .workspaceSwitchBlocked(switchResult.message)
            }
        }

        guard canNavigate(), workspaceManager.activeWorkspaceID == route.workspaceID else { return .workspaceUnavailable }
        // A pending question cannot wait for its own run to finish before the user can answer it.
        if departure != route.workspaceID, route.interactionID != nil,
           let active = workspaceManager.activeWorkspace,
           let shared = await routeIfEligible(
               window: window, route: route, workspace: active, departureWorkspaceID: active.id,
               canReadRunningTranscript: false, canNavigate: canNavigate
           ) { return shared }
        let result = await window.navigateAgentDeepLinkTab(
            route.tabID, sessionID: route.sessionID, workspaceID: route.workspaceID,
            onDeferredSuccess: { [weak window] in window?.finishAgentRoutePresentation(route) }
        )
        guard result == .routed else { return result }
        guard canNavigate(), let activeWorkspace = workspaceManager.activeWorkspace,
              activeWorkspace.id == route.workspaceID else { return .workspaceUnavailable }
        guard AppDeepLinkRouter.containsAgentDeepLinkTab(route.tabID, in: activeWorkspace) else { return .tabUnavailable }
        window.finishAgentRoutePresentation(route)
        return .routed
    }

    private static func routeIfEligible(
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
            if let sessionID = route.sessionID ?? window.workspaceManager.activeAgentSessionID(forTabID: route.tabID),
               AgentWindowSessionProjection.canPresent(vm, tabID: route.tabID, expectedSessionID: sessionID)
            {
                window.focusWindowIfPossible()
                if window.promptManager.activeComposeTabID != route.tabID {
                    await window.promptManager.switchComposeTab(route.tabID)
                } else if vm.ui.sharedSession.current?.sessionID != sessionID || vm.ui.sharedSession.current?.isCurrent() != true {
                    _ = vm.presentSharedSessionIfNeeded(tabID: route.tabID)
                }
                let wasActive = vm.isAgentModeActive
                guard !Task.isCancelled, canNavigate(), window.workspaceManager.activeWorkspaceID == route.workspaceID,
                      window.promptManager.activeComposeTabID == route.tabID,
                      let projection = vm.ui.sharedSession.current, projection.tabID == route.tabID,
                      projection.sessionID == sessionID, await projection.prepareForRoute()
                else { return .tabUnavailable }
                if !Task.isCancelled, canNavigate(), window.workspaceManager.activeWorkspaceID == route.workspaceID,
                   window.promptManager.activeComposeTabID == route.tabID,
                   !wasActive || vm.isAgentModeActive,
                   vm.ui.sharedSession.current === projection, projection.isCurrent(), projection.transcript.snapshot != nil,
                   (route.interactionID == nil && (!projection.isRetainedSession || canReadRunningTranscript)) || projection.hasInteractiveRoute
                {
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
        _ text: String, draftOrigin: AgentComposerSubmitAttempt.DraftOrigin, peerInput: (any AgentPeerComposerInput)? = nil
    ) async -> AgentModeViewModel.UserTurnSubmissionResult {
        let vm = location.window.agentModeViewModel
        guard !Task.isCancelled, SessionAdminWindows.isCurrent(self),
              let target = vm.makeComposerSubmitTarget(tabID: session.tabID, session: session),
              target.route == .existingAgentSession
        else {
            return .blocked(message: "The session changed before Send.")
        }
        return await vm.submitUserTurnCreatingSessionIfNeeded(
            text: text, target: target, draftOrigin: draftOrigin, peerInput: peerInput, createAndActivateSessionTab: { nil }
        )
    }

    func cancelHumanRun(target: AgentRunCancelTarget) async -> Bool {
        let vm = location.window.agentModeViewModel
        guard !Task.isCancelled, SessionAdminWindows.isCurrent(self) else { return false }
        guard target == AgentSessionRuntimeStore.captureSharedTurnTarget(for: session).cancellation else { return false }
        return await vm.cancelAgentRun(target: target, completion: .terminalPublished)
    }
}
