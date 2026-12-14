import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

/// App-owned target resolution and dispatch for local direct sends.
@MainActor
enum AgentsMapDirectSendRouting {
    typealias Wire = AgentsMapDirectSend

    static func resolve(_ lookup: Wire.Lookup, epoch: UUID) -> Wire.Response {
        let request = Wire.Request.resolve(lookup)
        let windows = WindowStatesManager.shared
        guard !windows.isTerminating else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetUnavailable)
        }
        var match: (WindowState, AgentTabSession)?
        for window in windows.allWindows where !window.isClosing && window.nsWindow != nil {
            let model = window.agentModeViewModel
            guard let workspaceManager = model.workspaceManager, workspaceManager.isInitialized,
                  workspaceManager.activeWorkspaceID != nil else { continue }
            do {
                guard let session = try model.authoritativeLiveSession(for: lookup.sessionID) else { continue }
                guard match == nil else {
                    return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .ambiguousTarget)
                }
                match = (window, session)
            } catch {
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .ambiguousTarget)
            }
        }
        guard let (window, session) = match else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetUnavailable)
        }
        guard windows.agentsMapVisualWindow(withID: window.windowID) === window else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .ambiguousTarget)
        }
        guard lookup.tabID.map({ $0 == session.tabID }) != false else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetChanged)
        }
        guard lookup.workspaceID.map({ $0 == window.workspaceManager.activeWorkspaceID }) != false else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .workspaceNotActive)
        }
        switch capture(window: window, session: session, sessionID: lookup.sessionID, epoch: epoch) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(capture):
            if let (status, code) = window.agentModeViewModel.agentsMapResidentRefusal(capture.resident) {
                return AgentsMapDirectSendService.refusal(request, status: status, code: code)
            }
            return .resolve(status: .ready, target: capture.target, reason: nil)
        }
    }

    private struct CaptureFailure: Error {
        let code: Wire.Reason.Code
        init(_ code: Wire.Reason.Code) {
            self.code = code
        }
    }

    private struct Capture {
        let target: Wire.Target
        let resident: MCPResidentTarget
        let writer: AgentSessionRuntimeStore.Command
    }

    /// A writer may outlive a tab. Count physical claims, including stashes and same-ID
    /// duplicates, every time an already resolved target crosses a dispatch boundary.
    private static func ownsOpenTab(_ target: Wire.Target, in manager: WorkspaceManagerViewModel) -> Bool {
        guard manager.isInitialized, manager.activeWorkspaceID == target.workspaceID,
              let owner = manager.composeTabCarrierWorkspace(workspaceID: target.workspaceID),
              !owner.workspace.composeTabsDecodeWasLossy
        else { return false }
        let claims = manager.sessionCarriers(sessionIDs: [target.sessionID], tabIDs: [target.tabID])
        guard claims.count == 1, let claim = claims.first else { return false }
        return claim.stashedTabID == nil && claim.workspaceID == target.workspaceID
            && claim.tab.id == target.tabID && claim.tab.activeAgentSessionID == target.sessionID
    }

    private static func capture(
        window: WindowState, session: AgentTabSession, sessionID: UUID, epoch: UUID
    ) -> Result<Capture, CaptureFailure> {
        let model = window.agentModeViewModel
        guard AgentModeViewModel.isMCPResidentAppOwned(session) else {
            return .failure(.init(.targetNotResident))
        }
        guard window.mcpServer.windowToolsEnabled else { return .failure(.init(.windowToolsDisabled)) }
        guard let resident = try? model.mcpResidentTarget(
            sessionID: sessionID, requiringLoadedState: true, exactVisualWindow: window, knownSession: session
        ), let generation = resident.endpoint.persistentBindingGeneration,
        let writer = model.agentsMapResidentWriter(resident) else {
            return .failure(.init(.targetUnavailable))
        }
        let endpoint = resident.endpoint
        guard endpoint.windowID == model.runtimeHost.routeID,
              let target = try? Wire.Target(
                  windowID: window.windowID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
                  sessionID: endpoint.sessionID, appEpoch: epoch, persistentBindingGeneration: generation,
                  bindingTransitionGeneration: endpoint.bindingTransitionGeneration
              ) else { return .failure(.init(.targetChanged)) }
        guard let manager = model.workspaceManager, ownsOpenTab(target, in: manager) else {
            return .failure(.init(.targetChanged))
        }
        return .success(Capture(target: target, resident: resident, writer: writer))
    }

    static func submit(
        id: UUID, expected: Wire.Target, text: String, metadata: AgentExternalInputMetadata
    ) async -> Wire.Response {
        let request = Wire.Request.submit(id: id, target: expected, text: text)
        let windows = WindowStatesManager.shared
        guard let window = windows.agentsMapVisualWindow(withID: expected.windowID) else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetUnavailable)
        }
        let model = window.agentModeViewModel
        guard let workspaceManager = model.workspaceManager, workspaceManager.isInitialized,
              workspaceManager.activeWorkspaceID == expected.workspaceID
        else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .workspaceNotActive)
        }
        let session: AgentTabSession
        do {
            guard let live = try model.authoritativeLiveSession(for: expected.sessionID) else {
                return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetUnavailable)
            }
            session = live
        } catch {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .ambiguousTarget)
        }
        let captured: Capture
        switch capture(window: window, session: session, sessionID: expected.sessionID, epoch: expected.appEpoch) {
        case let .failure(failure):
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: failure.code)
        case let .success(capture):
            captured = capture
        }
        guard captured.target == expected else {
            return AgentsMapDirectSendService.refusal(request, status: .closedOrMissing, code: .targetChanged)
        }
        let capturedEndpoint = captured.resident.endpoint
        return await model.agentsMapSubmitResidentTask(
            captured.resident, incarnation: expected, requestID: id, text: text, writer: captured.writer, externalInputMetadata: metadata
        ) { [weak window, weak model, weak workspaceManager, weak session] in
            guard let window, let model, let workspaceManager, let session else { return false }
            return windows.agentsMapVisualWindow(withID: expected.windowID) === window && window.mcpServer.windowToolsEnabled
                && model.workspaceManager === workspaceManager && ownsOpenTab(expected, in: workspaceManager)
                && model.runtimeHost.routeID == capturedEndpoint.windowID
                && model.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: session.tabID) == capturedEndpoint
                && ((try? model.authoritativeLiveSession(for: expected.sessionID)) === session)
                && AgentModeViewModel.isMCPResidentAppOwned(session) && !session.bindingTransitionInProgress
                && session.persistentSessionBindingIdentity?.generation == expected.persistentBindingGeneration
                && String(session.bindingTransitionGeneration) == expected.bindingTransitionGeneration
                && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: expected.sessionID)
                && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: expected.sessionID)
        }
    }
}
