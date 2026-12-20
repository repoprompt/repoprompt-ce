import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptShared

extension MCPServerViewModel {
    /// Builds the `session_admin` service for one call.
    ///
    /// The caller endpoint resolver is the same exact run-routing resolver `agent_session_link` and
    /// `self_compact` use: it can never be supplied, hinted, or explicitly bound by the caller.
    func sessionAdminToolService(
        route routeResources: MCPHostRouteResources,
        requireTargetWindow: @escaping @MainActor () throws -> WindowState
    ) -> SessionAdminMCPToolService {
        let scopes = AgentSessionLinkRuntimeBridge.shared.delegationScopes
        return SessionAdminMCPToolService(
            captureRequestMetadata: { [self] in await captureRequestMetadata() },
            requireTargetWindow: requireTargetWindow,
            resolveObserverEndpoint: { [self] metadata, targetWindow in
                await resolveAgentSessionLinkObserverEndpoint(route: routeResources, metadata: metadata, targetWindow: targetWindow)
            },
            scopes: { scopes },
            administration: { AgentSessionLinkRuntimeBridge.shared.sessionAdministrationFrontDoor },
            openWorkspace: { selector, endpoint, window, metadata in
                guard let window else { return OverseerWorkspaceOpen.ineligible }
                return try await OverseerWorkspaceOpen(
                    route: routeResources, window: window, client: window.workspaceManager.domainWorkspaceAuthorityClient,
                    callerIsCurrent: { endpoint in endpoint.windowID == window.windowID && !window.isClosing && window.nsWindow != nil },
                    presentationIsCurrent: { true }
                ).execute(selector: selector, endpoint: endpoint, metadata: metadata)
            }
        )
    }
}

/// The registered route authenticates the caller. Only a one-time approval needs a physical presenter.
@MainActor
struct OverseerWorkspaceOpen {
    let route: MCPHostRouteResources
    let window: WindowState?
    let client: DomainWorkspaceAuthorityClient?
    let callerIsCurrent: @MainActor @Sendable (DomainAgentSessionLinkEndpointIdentity) -> Bool
    let presentationIsCurrent: @MainActor @Sendable () -> Bool

    static var ineligible: Value {
        workspaceOpenRefusal("workspace_open_caller_ineligible", "The requesting Agent session is no longer eligible to open this workspace.")
    }

    func execute(
        selector: SessionAdminMCPToolService.WorkspaceSelector,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        metadata: MCPRequestMetadata
    ) async throws -> Value {
        let ineligible = Self.ineligible
        let fullAccess = OverseerAuthorizationEngine.current.mayOpenWorkspaceWithoutApproval
        let attachedWindow = window?.nsWindow
        let livePresenter: @MainActor @Sendable () -> WindowState? = {
            guard let window, !window.isClosing, let attachedWindow, window.nsWindow === attachedWindow,
                  presentationIsCurrent() else { return nil }
            return window
        }
        let routeID = route.identity.routeID
        let unavailable = Self.workspaceOpenRefusal("workspace_unavailable", "Saved workspace is unavailable.")
        let bindings = route.runRouteBindings
        guard let connection = metadata.connectionID, let run = bindings.connectionIDToRunID[connection],
              let token = await ServerNetworkManager.shared.overseerWorkspaceOpenRouteToken(
                  runID: run, windowID: routeID, tabID: endpoint.tabID
              ), token.observerEndpoint == endpoint, token.connectionID == connection else { return ineligible }
        let canDispatch: @MainActor @Sendable () -> Bool = {
            guard !route.isClosing, callerIsCurrent(endpoint) else { return false }
            if fullAccess {
                guard OverseerAuthorizationEngine.current.mayOpenWorkspaceWithoutApproval else { return false }
            } else {
                guard livePresenter() != nil else { return false }
            }
            return bindings.hasCurrentCatalogRouteToken(token, expectedTabID: endpoint.tabID)
                && ServerNetworkManager.shared.claimWorkspaceOpenDispatch(token: token) { true }
                && ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.agentSessionLink)
                && ToolAvailabilityStore.shared.isEnabled(MCPWindowToolName.sessionAdmin)
                && AgentSessionLinkRuntimeBridge.shared.overseerBootstrapState(for: endpoint) != nil
        }
        guard canDispatch() else { return ineligible }
        let routing = WindowState.sharedMCPWindowRouting
        let destination: WorkspaceModel.AgentOpenDestination
        let folderPlan: DomainWorkspaceAuthorityClient.AgentFolderPlan?
        switch selector {
        case let .id(id):
            guard let workspace = await routing.savedWorkspaceForAgentOpen(id: id, source: livePresenter(), client: client) else { return unavailable }
            destination = workspace.agentOpenDestination
            folderPlan = nil
        case let .folder(raw):
            guard let client else { return unavailable }
            let result = await client.planAgentFolder(raw)
            guard canDispatch() else { return ineligible }
            switch result {
            case let .failure(refusal): return try Self.folderPlanRefusal(refusal)
            case let .success(plan):
                try Task.checkCancellation()
                if plan.matches.count > 1 { return ambiguousAgentWorkspaces(plan.matches) }
                guard let choice = plan.destination else { return unavailable }
                folderPlan = plan
                destination = choice
            }
        }
        guard canDispatch() else { return ineligible }
        try Task.checkCancellation()
        if !fullAccess {
            guard let window = livePresenter() else { return ineligible }
            let request = WorkspaceApprovalRequest(
                clientID: "Agent \(endpoint.sessionID.uuidString)", operation: .openWorkspace,
                workspaceName: destination.name, workspaceID: destination.id,
                folderPath: folderPlan?.creation == nil ? nil : folderPlan?.folder.path,
                workspaceRoots: destination.repoPaths, windowID: window.windowID
            )
            let result = await awaitWorkspaceOpenApproval(request, eligible: canDispatch)
            try Task.checkCancellation()
            guard canDispatch(), let result else { return ineligible }
            switch result {
            case .approved(alwaysAllow: false): break
            case .timeout:
                return Self.workspaceOpenRefusal("workspace_open_approval_expired", "Workspace opening approval expired.")
            case .approved, .denied:
                return Self.workspaceOpenRefusal("workspace_open_denied", "Workspace opening was not approved.")
            }
        }
        let id = destination.id
        if let folderPlan {
            guard let client else { return unavailable }
            guard await ServerNetworkManager.shared.overseerWorkspaceOpenRouteToken(
                runID: run, windowID: routeID, tabID: endpoint.tabID
            ) == token else { return ineligible }
            let resolution = try await client.resolveAgentFolder(folderPlan.folder.input, approved: folderPlan, fileURL: {
                livePresenter()?.workspaceManager.workspaceFileURL(for: $0)
                    ?? WorkspaceManagerViewModel.documentURL(for: $0, baseRoot: route.workspaceStorageDirectory)
            }, canDispatch: canDispatch)
            guard canDispatch() else { return ineligible }
            switch resolution {
            case let .resolved(workspaceID) where workspaceID == id: break
            case let .ambiguous(matches): return ambiguousAgentWorkspaces(matches)
            case .ineligible: return ineligible
            case .resolved, .unavailable: return unavailable
            }
        }
        await routing.waitForAgentWorkspaceRestore(id: id)
        try Task.checkCancellation()
        guard canDispatch() else { return ineligible }
        guard let current = await routing.savedWorkspaceForAgentOpen(id: id, source: livePresenter(), client: client),
              current.agentOpenDestination == destination else { return unavailable }
        if let folderPlan {
            guard let client else { return unavailable }
            let replanned = await client.planAgentFolder(folderPlan.folder.input)
            try Task.checkCancellation()
            guard case let .success(latest) = replanned, latest.creation == nil,
                  latest.destination == destination, latest.folder == folderPlan.folder else { return unavailable }
        }
        let rootsExist = await WorkspaceManagerViewModel.agentOpenRootsExist(current.repoPaths)
        guard await ServerNetworkManager.shared.overseerWorkspaceOpenRouteToken(
            runID: run, windowID: routeID, tabID: endpoint.tabID
        ) == token else { return ineligible }
        try Task.checkCancellation()
        guard canDispatch() else { return ineligible }
        guard rootsExist else { return try Self.folderPlanRefusal(.folderUnavailable) }
        let result = try await routing.ensureAgentWorkspaceWindow(
            current, sourceWindowID: livePresenter()?.windowID, agentFolder: folderPlan?.folder, canDispatch: canDispatch
        ) { claim in
            ServerNetworkManager.shared.claimWorkspaceOpenDispatch(token: token, claim: claim)
        }
        guard canDispatch() else { return ineligible }
        let status: String
        let windowID: Int
        switch result {
        case let .opened(id): (status, windowID) = ("opened", id)
        case let .alreadyOpen(id): (status, windowID) = ("already_open", id)
        case .ineligible:
            return ineligible
        case .failed:
            return Self.workspaceOpenRefusal("window_open_failed", "Workspace window could not be opened.")
        case let .unconfirmed(id):
            return Self.workspaceOpenRefusal(
                "window_open_unconfirmed",
                "Window opening was requested but the destination could not be confirmed. Check open windows before retrying.",
                windowID: id
            )
        }
        return .object(["status": .string(status), "workspace_id": .string(id.uuidString), "window_id": .int(windowID)])
    }

    static func folderPlanRefusal(_ refusal: DomainWorkspaceAuthorityClient.AgentFolderPlanRefusal) throws -> Value {
        switch refusal {
        case .folderUnavailable:
            return workspaceOpenRefusal("workspace_folder_unavailable", "A required workspace folder is unavailable.")
        case .catalogUnavailable:
            return workspaceOpenRefusal("workspace_catalog_unavailable", "The saved workspace catalog is not ready or is read-only.")
        case .catalogIncomplete:
            return workspaceOpenRefusal(
                "workspace_catalog_incomplete",
                "Some saved workspaces cannot be read, so a new workspace cannot safely be created for this folder. "
                    + "Open by workspace_id or repair the unavailable workspaces."
            )
        case .cancelled:
            try Task.checkCancellation()
            return ineligible
        }
    }

    private func ambiguousAgentWorkspaces(_ matches: [DomainWorkspaceCatalogEntry]) -> Value {
        .object([
            "status": .string("refused"),
            "reason": .string("workspace_ambiguous"),
            "detail": .string("Multiple saved workspaces match this folder. Retry with workspace_id."),
            "candidates": .array(matches.map {
                .object(["workspace_id": .string($0.workspaceID.uuidString), "name": .string($0.name)])
            })
        ])
    }

    private func awaitWorkspaceOpenApproval(
        _ request: WorkspaceApprovalRequest,
        eligible: @escaping @MainActor @Sendable () -> Bool
    ) async -> WorkspaceApprovalResult? {
        let deadline = ContinuousClock.now + .seconds(WorkspaceApprovalManager.approvalBudgetSeconds)
        return await withTaskGroup(of: WorkspaceApprovalResult?.self) { group in
            group.addTask { await WorkspaceApprovalManager.shared.requestApproval(for: request) }
            group.addTask {
                while !Task.isCancelled, await eligible() {
                    if ContinuousClock.now >= deadline { return .timeout }
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { break }
                }
                return nil
            }
            let decision = await group.next() ?? nil
            group.cancelAll()
            return decision
        }
    }

    private static func workspaceOpenRefusal(_ reason: String, _ detail: String, windowID: Int? = nil) -> Value {
        var value: [String: Value] = ["status": .string("refused"), "reason": .string(reason), "detail": .string(detail)]
        if let windowID { value["window_id"] = .int(windowID) }
        return .object(value)
    }
}
