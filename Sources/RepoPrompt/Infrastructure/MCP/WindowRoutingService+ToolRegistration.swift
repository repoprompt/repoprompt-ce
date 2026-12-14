import Foundation
import MCP
import Ontology
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptMCPServer
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension WindowRoutingService {
    private func resolveCreationTargetWindow(windowID: Int?, connectionID: UUID?) async throws -> WindowState {
        let windows = windowStates.allWindows
        if let windowID {
            guard let exactWindow = windows.first(where: { $0.windowID == windowID }) else {
                let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
                throw MCPError.invalidParams("Unknown window_id \(windowID). Valid window IDs: \(validIDs)")
            }
            return exactWindow
        }

        if let connectionID,
           let selectedWindowID = await networkMgr.selectedWindow(for: connectionID),
           let selectedWindow = windows.first(where: { $0.windowID == selectedWindowID })
        {
            return selectedWindow
        }

        if let onlyWindow = windows.only {
            return onlyWindow
        }
        let available = windows.map(\.windowID).sorted().map(String.init).joined(separator: ", ")
        throw MCPError.invalidParams("Ambiguous window choice for bind_context tab creation. Supply window_id. Available windows: \(available)")
    }

    private func clearNonRunScopedBindingsAcrossWindows(
        for connectionID: UUID,
        excludingWindowID: Int? = nil
    ) {
        for window in windowStates.allWindows where window.windowID != excludingWindowID {
            _ = window.mcpServer.clearNonRunScopedBinding(route: window.mcpServer.routeResources, forConnection: connectionID)
        }
    }

    private func bindTarget(
        _ target: ResolvedBindTarget,
        connectionID: UUID,
        clientName: String?,
        expectedFileAuthority: MCPFrozenFileToolAuthority? = nil,
        currentness: BindTargetCurrentness = .activeTab
    ) async throws -> Bool {
        guard let targetWindow = windowStates.allWindows.first(where: { $0.windowID == target.windowID }) else {
            throw MCPError.invalidParams("Window \(target.windowID) not found")
        }
        // Failure injection runs before either owner changes. Production affinity is published
        // by the network owner only after the serialized, validated tab replacement succeeds.
        try await setActiveWindowForCurrentConnection?(target.windowID)
        return try await networkMgr.withValidatedWindowBinding(
            windowID: target.windowID,
            connectionID: connectionID
        ) { [self] in
            var bindingChanged = false
            if let expectedFileAuthority {
                guard bindTargetIsCurrent(target, currentness: currentness) else {
                    throw staleBindTargetError()
                }
                let didBind = try await targetWindow.mcpServer.performIfFileToolAuthorityIsCurrent(
                    route: targetWindow.mcpServer.routeResources,
                    expectedFileAuthority,
                    tabID: target.tabID,
                    workspaceID: target.workspaceID
                ) {
                    guard bindTargetIsCurrent(target, currentness: currentness) else {
                        throw staleBindTargetError()
                    }
                    let existingBinding = targetWindow.mcpServer.connectionBindingSnapshot(
                        route: targetWindow.mcpServer.routeResources,
                        forConnection: connectionID
                    )
                    guard !connectionBindingMatchesTarget(existingBinding, target: target) else {
                        targetWindow.mcpServer.updateBoundFileToolAuthority(
                            route: targetWindow.mcpServer.routeResources,
                            connectionID: connectionID,
                            tabID: target.tabID,
                            workspaceID: target.workspaceID,
                            authority: expectedFileAuthority
                        )
                        return
                    }
                    try targetWindow.mcpServer.bindTabForConnection(
                        route: targetWindow.mcpServer.routeResources,
                        connectionID: connectionID,
                        clientName: clientName,
                        tabID: target.tabID,
                        workspaceID: target.workspaceID,
                        windowID: target.windowID,
                        frozenFileToolAuthority: expectedFileAuthority
                    )
                    clearNonRunScopedBindingsAcrossWindows(
                        for: connectionID,
                        excludingWindowID: target.windowID
                    )
                    bindingChanged = true
                }
                guard didBind else {
                    throw staleBindTargetError()
                }
            } else {
                let existingBinding = targetWindow.mcpServer.connectionBindingSnapshot(
                    route: targetWindow.mcpServer.routeResources,
                    forConnection: connectionID
                )
                guard !connectionBindingMatchesTarget(existingBinding, target: target) else {
                    return false
                }
                try targetWindow.mcpServer.bindTabForConnection(
                    route: targetWindow.mcpServer.routeResources,
                    connectionID: connectionID,
                    clientName: clientName,
                    tabID: target.tabID,
                    workspaceID: target.workspaceID,
                    windowID: target.windowID
                )
                clearNonRunScopedBindingsAcrossWindows(
                    for: connectionID,
                    excludingWindowID: target.windowID
                )
                bindingChanged = true
            }
            return bindingChanged
        }
    }

    private func bindAuthorityFailureResponse(
        _ failure: MCPServerViewModel.FileToolAuthorityFailure,
        connectionID: UUID
    ) async -> BindContextResponse {
        await BindContextResponse(
            binding: currentBindingSummary(for: connectionID),
            changed: false,
            error: failure.localizedDescription,
            errorCode: failure.errorCode,
            retryable: failure.retryable,
            retryAfterMilliseconds: MCPServerViewModel.FileToolAuthorityFailure.retryAfterMilliseconds
        )
    }

    private func connectionBindingMatchesTarget(
        _ binding: MCPConnectionBindingSnapshot,
        target: ResolvedBindTarget
    ) -> Bool {
        binding.windowID == target.windowID
            && binding.workspaceID == target.workspaceID
            && binding.tabID == target.tabID
            && binding.explicitlyBound
            && binding.runID == nil
    }

    private func bindTargetIsCurrent(
        _ target: ResolvedBindTarget,
        currentness: BindTargetCurrentness
    ) -> Bool {
        switch currentness {
        case .exactContext:
            guard let window = windowStates.allWindows.first(where: { $0.windowID == target.windowID }),
                  let candidate = window.workspaceManager.storedBindingCandidate(forContextID: target.tabID),
                  candidate.workspaceID == target.workspaceID
            else { return false }
            return WorkspaceRootSetKey(paths: candidate.repoPaths) == WorkspaceRootSetKey(paths: target.repoPaths)
        case .activeTab:
            let currentTarget = try? resolveActiveTabBindTarget(
                windowID: target.windowID,
                expectedWorkspaceID: target.workspaceID,
                matchedBy: target.matchedBy,
                normalizedWorkingDirs: target.normalizedWorkingDirs
            )
            return currentTarget?.tabID == target.tabID
        }
    }

    #if DEBUG
        func test_bindTarget(
            windowID: Int,
            workspaceID: UUID,
            tabID: UUID,
            repoPaths: [String],
            connectionID: UUID,
            authority: MCPFrozenFileToolAuthority
        ) async throws -> Bool {
            try await bindTarget(
                ResolvedBindTarget(
                    windowID: windowID,
                    workspaceID: workspaceID,
                    workspaceName: "Test Workspace",
                    tabID: tabID,
                    tabName: "Test Context",
                    repoPaths: repoPaths,
                    matchedBy: "context_id",
                    createdTab: false,
                    normalizedWorkingDirs: nil
                ),
                connectionID: connectionID,
                clientName: "BindContextFileAuthorityTests",
                expectedFileAuthority: authority,
                currentness: .exactContext
            )
        }
    #endif

    private func staleBindTargetError() -> MCPError {
        MCPError.invalidRequest(
            "The requested bind target changed while its root authority was being resolved. " +
                "The existing MCP binding was not changed. Bind the intended context again."
        )
    }

    private func resolveActiveTabBindTarget(
        windowID: Int,
        expectedWorkspaceID: UUID? = nil,
        matchedBy: String,
        normalizedWorkingDirs: [String]? = nil
    ) throws -> ResolvedBindTarget {
        let window = try resolveWindowForBinding(windowID: windowID)
        guard let workspace = window.workspaceManager.activeWorkspace,
              expectedWorkspaceID == nil || workspace.id == expectedWorkspaceID,
              let tab = workspace.composeTabs.first(where: { $0.id == workspace.activeComposeTabID })
              ?? workspace.composeTabs.first
        else {
            throw MCPError.invalidParams(
                "Window \(windowID) does not have the requested active workspace/tab context. Use bind_context op=list to discover available context_id values."
            )
        }
        return ResolvedBindTarget(
            windowID: window.windowID,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            tabID: tab.id,
            tabName: tab.name,
            repoPaths: workspace.repoPaths,
            matchedBy: matchedBy,
            createdTab: false,
            normalizedWorkingDirs: normalizedWorkingDirs
        )
    }

    nonisolated static func missingWorkingDirsRootProjectionPaths(
        requestedRoots: [String],
        loadedRoots: [String]
    ) -> [String] {
        let loadedRootKeys = Set(WorkspaceRootSetKey(paths: loadedRoots).normalizedPaths.map { $0.lowercased() })
        return WorkspaceRootSetKey(paths: requestedRoots).normalizedPaths
            .filter { !loadedRootKeys.contains($0.lowercased()) }
    }

    private func ensureWorkingDirsRootProjectionIsLoaded(
        _ target: ResolvedBindTarget,
        requestedRoots: [String]
    ) async throws -> MCPFrozenFileToolAuthority {
        let window = try resolveWindowForBinding(windowID: target.windowID)
        let resolution = try await window.mcpServer.resolveFileToolAuthority(
            route: window.mcpServer.routeResources,
            tabID: target.tabID,
            workspaceID: target.workspaceID
        )
        let scopedRoots = await window.promptManager.workspaceFileContextStore
            .rootRefs(scope: resolution.lookupContext.rootScope)
        let loadedRoots = resolution.lookupContext.bindingProjection?.visibleLogicalRootRefs ?? scopedRoots
        let missingRoots = Self.missingWorkingDirsRootProjectionPaths(
            requestedRoots: requestedRoots,
            loadedRoots: loadedRoots.map(\.standardizedFullPath)
        )
        guard missingRoots.isEmpty else {
            throw MCPError.invalidRequest(
                "working_dirs matched workspace '\(target.workspaceName)', but its active tab '\(target.tabName)' " +
                    "(context_id \(target.tabID.uuidString)) in window \(target.windowID) does not have the requested " +
                    "root projection loaded. Missing roots: \(missingRoots.joined(separator: ", ")). " +
                    "The existing MCP binding was not changed. Activate a tab whose file tree contains those roots, " +
                    "then bind again with the same working_dirs."
            )
        }
        return resolution
    }

    private func ensureBindTargetFileAuthority(
        _ target: ResolvedBindTarget
    ) async throws -> MCPFrozenFileToolAuthority {
        let window = try resolveWindowForBinding(windowID: target.windowID)
        return try await window.mcpServer.resolveFileToolAuthority(
            route: window.mcpServer.routeResources,
            tabID: target.tabID,
            workspaceID: target.workspaceID
        )
    }

    private func listBindContextWindows(
        filterWindowID: Int?,
        currentWindowID: Int?,
        bindingSummary: MCPBindContextBindingSummary
    ) throws -> [MCPBindContextWindowSummary] {
        let windows = windowStates.allWindows
        if let filterWindowID, !windows.contains(where: { $0.windowID == filterWindowID }) {
            let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
            throw MCPError.invalidParams("Unknown window_id \(filterWindowID). Valid window IDs: \(validIDs)")
        }

        return windows.compactMap { window in
            guard filterWindowID == nil || window.windowID == filterWindowID else { return nil }
            let workspace = window.workspaceManager.activeWorkspace
            let tabs = workspace?.composeTabs ?? []
            let activeContextID = workspace?.activeComposeTabID
            let workspaceID = workspace?.id
            let workspaceName = Self.bindContextWorkspaceDisplayName(workspace) ?? ""
            let repoPaths = workspace.map { WorkspaceManagerViewModel.loadableRepoPaths(for: $0) } ?? []
            let tabSummaries = tabs.compactMap { tab -> MCPBindContextTabSummary? in
                guard let workspaceID else { return nil }
                return MCPBindContextTabSummary(
                    contextID: tab.id,
                    name: tab.name,
                    workspaceID: workspaceID,
                    workspaceName: workspaceName,
                    isActive: activeContextID == tab.id,
                    isBound: bindingSummary.bindingKind == "tab_context" && bindingSummary.windowID == window.windowID && bindingSummary.contextID == tab.id,
                    repoPaths: repoPaths
                )
            }
            return MCPBindContextWindowSummary(
                windowID: window.windowID,
                isCurrentWindow: currentWindowID == window.windowID,
                workspace: workspace.map { MCPBindContextWorkspaceSummary(id: $0.id, name: Self.bindContextWorkspaceDisplayName($0) ?? $0.name) },
                activeContextID: activeContextID,
                tabs: tabSummaries
            )
        }
    }

    // ---------------------------------------------------------------------

    // MARK: Private Helpers

    /// ---------------------------------------------------------------------
    func updateCachedTools() async {
        var newTools: [Tool] = []

        newTools.append(
            Tool(canonicalName: MCPGlobalToolName.bindContext) { [weak self] args -> BindContextResponse in
                guard let self else {
                    throw MCPError.internalError("Service unavailable")
                }
                let invocationContext = try MCPInvocationContextBridge.require(toolName: MCPGlobalToolName.bindContext)

                let request = try Self.parseBindContextRequest(args)
                let connectionID = invocationContext.connectionID

                switch request.op {
                case .list:
                    let binding = await currentBindingSummary(for: connectionID)
                    let selectedWindowID: Int? = if let connectionID {
                        await networkMgr.selectedWindow(for: connectionID)
                    } else {
                        nil
                    }
                    let focusedWindowID = await MainActor.run {
                        self.windowStates.allWindows.first(where: { $0.isCurrentlyFocused })?.windowID
                    }
                    let currentWindowID = binding.windowID ?? selectedWindowID ?? focusedWindowID
                    let windows = try await MainActor.run {
                        try self.listBindContextWindows(
                            filterWindowID: request.windowID,
                            currentWindowID: currentWindowID,
                            bindingSummary: binding
                        )
                    }
                    return BindContextResponse(windows: windows, binding: binding)

                case .status:
                    return await BindContextResponse(binding: currentBindingSummary(for: connectionID))

                case .bind:
                    guard let connectionID else {
                        throw MCPError.internalError("No active connection context")
                    }
                    let clientName = invocationContext.metadata.clientName
                    do {
                        switch request.matchKind {
                        case .contextID:
                            let connectionPreferredWindow = await networkMgr.selectedWindow(for: connectionID)
                            let target = try await MainActor.run {
                                try self.resolveContextIDBindTarget(contextID: request.contextID!, windowID: request.windowID, connectionPreferredWindowID: connectionPreferredWindow)
                            }
                            let authority = try await ensureBindTargetFileAuthority(target)
                            let changed = try await bindTarget(
                                target,
                                connectionID: connectionID,
                                clientName: clientName,
                                expectedFileAuthority: authority,
                                currentness: .exactContext
                            )

                            let binding = await currentBindingSummary(for: connectionID)
                            let note = await MainActor.run { self.bindContextWindowNote(windowID: binding.windowID) }
                            return BindContextResponse(
                                binding: binding,
                                changed: changed,
                                matchedBy: target.matchedBy,
                                createdTab: target.createdTab,
                                normalizedWorkingDirs: target.normalizedWorkingDirs,
                                note: note
                            )
                        case .workingDirs:
                            let target = try await resolveWorkingDirsBindTarget(
                                workingDirs: request.workingDirs,
                                windowID: request.windowID,
                                createIfMissing: request.createIfMissing,
                                tabName: request.tabName,
                                connectionID: connectionID,
                                invocationContext: invocationContext
                            )

                            let tabTarget = try await MainActor.run {
                                try self.resolveActiveTabBindTarget(
                                    windowID: target.windowID,
                                    expectedWorkspaceID: target.workspaceID,
                                    matchedBy: target.matchedBy,
                                    normalizedWorkingDirs: target.normalizedWorkingDirs
                                )
                            }
                            let prospectiveLookupResolution = try await ensureWorkingDirsRootProjectionIsLoaded(
                                tabTarget,
                                requestedRoots: target.normalizedWorkingDirs
                            )
                            let changed = try await bindTarget(
                                tabTarget,
                                connectionID: connectionID,
                                clientName: clientName,
                                expectedFileAuthority: prospectiveLookupResolution
                            )

                            let binding = await currentBindingSummary(for: connectionID)
                            let note = await MainActor.run { self.bindContextWindowNote(windowID: binding.windowID) }
                            return BindContextResponse(
                                binding: binding,
                                changed: changed,
                                matchedBy: target.matchedBy,
                                createdTab: false,
                                createdWorkspace: target.createdWorkspace,
                                normalizedWorkingDirs: target.normalizedWorkingDirs,
                                note: note
                            )
                        case .windowID:
                            let windowID = request.windowID!
                            let target = try await MainActor.run {
                                try self.resolveActiveTabBindTarget(
                                    windowID: windowID,
                                    matchedBy: BindContextRequest.MatchKind.windowID.rawValue
                                )
                            }
                            let authority = try await ensureBindTargetFileAuthority(target)
                            let changed = try await bindTarget(
                                target,
                                connectionID: connectionID,
                                clientName: clientName,
                                expectedFileAuthority: authority
                            )

                            let binding = await currentBindingSummary(for: connectionID)
                            let note = await MainActor.run { self.bindContextWindowNote(windowID: binding.windowID) }
                            return BindContextResponse(
                                binding: binding,
                                changed: changed,
                                matchedBy: BindContextRequest.MatchKind.windowID.rawValue,
                                createdTab: false,
                                note: note
                            )
                        case .none:
                            throw MCPError.invalidParams("bind_context op='bind' requires context_id, working_dirs, or window_id.")
                        }
                    } catch let failure as MCPServerViewModel.FileToolAuthorityFailure {
                        return await bindAuthorityFailureResponse(failure, connectionID: connectionID)
                    }
                }
            }
        )

        // Always register manage_workspaces so clients can route workspaces/windows.
        // Per-connection policy in ServerNetworkManager may still filter it.
        newTools.append(
            // 3️⃣ manage_workspaces ---------------------------------------------
            Tool(canonicalName: MCPGlobalToolName.manageWorkspaces) { [weak self] args -> ManageWorkspacesResponse in
                guard let self else {
                    throw MCPError.internalError("Service unavailable")
                }
                let invocationContext = try MCPInvocationContextBridge.require(toolName: MCPGlobalToolName.manageWorkspaces)

                guard let action = args["action"]?.stringValue?.lowercased() else {
                    throw MCPError.invalidParams("Missing or invalid 'action' parameter")
                }

                let routingService = self
                switch action {
                case "list":
                    let includeHidden = args["include_hidden"]?.boolValue ?? false
                    // Load fresh workspace data from disk to ensure accurate repoPaths
                    // Then overlay window visibility information from in-memory state

                    // Get a workspace manager to load disk snapshot
                    guard let referenceManager = await MainActor.run(body: {
                        routingService.windowStates.allWindows.first?.workspaceManager
                    }) else {
                        return ManageWorkspacesResponse(action: "list", workspaces: [], status: "ok")
                    }

                    // Load authoritative workspace data and overlay incomplete two-phase restores
                    // as hidden recovery records.
                    let diskWorkspaces = await routingService.loadWorkspaceInventorySnapshot(
                        from: referenceManager,
                        includeHidden: includeHidden
                    )

                    // Build map of which windows are showing each workspace
                    let windowsByWorkspaceID: [UUID: Set<Int>] = await MainActor.run {
                        var result: [UUID: Set<Int>] = [:]
                        for ws in routingService.windowStates.allWindows {
                            if let activeID = ws.workspaceManager.activeWorkspace?.id {
                                result[activeID, default: []].insert(ws.windowID)
                            }
                        }
                        return result
                    }

                    // Build summaries from disk data with window visibility overlay.
                    // Hidden workspaces remain persisted/recoverable, but are excluded unless explicitly requested.
                    let summaries: [MCPWorkspaceSummary] = diskWorkspaces.map { model in
                        MCPWorkspaceSummary(
                            id: model.id,
                            name: model.name,
                            allRepoPaths: model.repoPaths,
                            showingWindowIDs: Array(windowsByWorkspaceID[model.id] ?? []).sorted(),
                            isHidden: model.isHiddenInMenus
                        )
                    }.sorted { lhs, rhs in
                        let lhsKey = lhs.name.lowercased()
                        let rhsKey = rhs.name.lowercased()
                        if lhsKey != rhsKey {
                            return lhsKey < rhsKey
                        }
                        if lhs.name != rhs.name {
                            return lhs.name < rhs.name
                        }
                        return lhs.id.uuidString < rhs.id.uuidString
                    }

                    return ManageWorkspacesResponse(action: "list", workspaces: summaries, status: "ok")

                case "switch":
                    // Validate required 'workspace' param for switch
                    guard let rawWorkspaceParam = args["workspace"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !rawWorkspaceParam.isEmpty
                    else {
                        throw MCPError.invalidParams("Missing required 'workspace' parameter (UUID or name) for 'switch' action.")
                    }

                    // Check if we should open in a new window
                    let openInNewWindow = args["open_in_new_window"]?.boolValue ?? false
                    let includeHidden = args["include_hidden"]?.boolValue ?? false

                    if openInNewWindow {
                        // ═══════════════════════════════════════════════════════════════
                        // OPEN IN NEW WINDOW MODE
                        // ═══════════════════════════════════════════════════════════════

                        // First, resolve the workspace model from disk (don't require an existing window)
                        let targetWorkspace = try await routingService.resolveWorkspaceForSwitch(rawWorkspaceParam: rawWorkspaceParam, includeHidden: includeHidden)

                        // Open a new window
                        let newWindow: WindowState
                        do {
                            newWindow = try await routingService.openRoutingWindow()
                        } catch let error as WindowOpenError {
                            throw MCPError.internalError("Failed to open new window: \(error.localizedDescription)")
                        } catch {
                            throw MCPError.internalError("Failed to open new window: \(error)")
                        }

                        // Wait for the target's catalog projection before switching.
                        await newWindow.awaitWorkspaceRoutingReadiness()
                        try Task.checkCancellation()

                        // Switch the new window to the target workspace
                        let switchResult = await newWindow.workspaceManager.requestWorkspaceSwitch(to: targetWorkspace, saveState: true)
                        if !switchResult.didSwitch {
                            throw MCPError.invalidRequest(switchResult.message ?? "Workspace switch was cancelled.")
                        }

                        // Bind this MCP connection to the new window
                        try await routingService.networkMgr.setActiveWindowForCurrentConnection(newWindow.windowID)

                        // Return success with the new window ID
                        return ManageWorkspacesResponse(
                            action: "switch",
                            workspaces: nil,
                            status: "ok",
                            windowID: newWindow.windowID
                        )
                    }

                    // ═══════════════════════════════════════════════════════════════
                    // STANDARD SWITCH MODE (switch existing window)
                    // ═══════════════════════════════════════════════════════════════

                    // Determine target window
                    let targetWindowIDArg = args["window_id"]?.intValue
                    let windows = await MainActor.run { routingService.windowStates.allWindows }

                    // Safe target window selection (no force-unwrap)
                    let targetWindowOpt: WindowState? = if let wid = targetWindowIDArg {
                        windows.first(where: { $0.windowID == wid })
                    } else {
                        windows.only
                    }

                    // Validate window selection or guide the client
                    if let wid = targetWindowIDArg, targetWindowOpt == nil {
                        let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
                        throw MCPError.invalidParams("Unknown window_id \(wid). Valid window IDs: \(validIDs)")
                    }
                    if targetWindowIDArg == nil, windows.count != 1 {
                        throw MCPError.invalidParams(Self.bindContextWindowSelectionMessage)
                    }
                    guard let targetWindow = targetWindowOpt else {
                        throw MCPError.invalidParams("No valid target window found")
                    }

                    // Resolve the target workspace model using hidden-aware UUID-or-name logic.
                    let targetModel = try await routingService.resolveWorkspaceForSwitch(rawWorkspaceParam: rawWorkspaceParam, includeHidden: includeHidden)

                    await targetWindow.awaitWorkspaceRoutingReadiness(for: targetModel.id)
                    try Task.checkCancellation()
                    let switchResult = await targetWindow.workspaceManager.requestWorkspaceSwitch(to: targetModel, saveState: true)
                    if !switchResult.didSwitch {
                        throw MCPError.invalidRequest(switchResult.message ?? "Workspace switch was cancelled.")
                    }

                    if Self.shouldBindConnectionAfterStandardWorkspaceSwitch(explicitWindowIDProvided: targetWindowIDArg != nil) {
                        try await routingService.networkMgr.setActiveWindowForCurrentConnection(targetWindow.windowID)
                    }

                    return ManageWorkspacesResponse(action: "switch", workspaces: nil, status: "ok")

                case "create":
                    // Create a new workspace
                    guard let workspaceName = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !workspaceName.isEmpty
                    else {
                        throw MCPError.invalidParams("Missing required 'name' parameter for 'create' action.")
                    }

                    let rawFolderPath = args["folder_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let initialRepoPaths: [String]
                    if let rawFolderPath, !rawFolderPath.isEmpty {
                        let expandedPath = (rawFolderPath as NSString).expandingTildeInPath
                        var isDirectory: ObjCBool = false
                        guard FileManager.default.fileExists(atPath: expandedPath, isDirectory: &isDirectory),
                              isDirectory.boolValue
                        else {
                            throw MCPError.invalidParams("Folder does not exist or is not a directory: \(expandedPath)")
                        }
                        let normalizedPath = (expandedPath as NSString).standardizingPath
                        initialRepoPaths = [normalizedPath]
                    } else {
                        initialRepoPaths = []
                    }

                    // Check if we should open in a new window
                    let openInNewWindow = args["open_in_new_window"]?.boolValue ?? false
                    let switchToCreated = args["switch_to_created"]?.boolValue ?? true

                    // Determine target window for approval
                    let targetWindowIDArg = args["window_id"]?.intValue
                    let (windows, focusedWindowID) = await MainActor.run { () -> ([WindowState], Int?) in
                        let allWindows = routingService.windowStates.allWindows
                        let focusedID = allWindows.first(where: { $0.isCurrentlyFocused })?.windowID
                        return (allWindows, focusedID)
                    }

                    let approvalWindowOpt: WindowState? = {
                        if let wid = targetWindowIDArg {
                            return windows.first(where: { $0.windowID == wid })
                        }
                        if openInNewWindow {
                            if let focusedID = focusedWindowID {
                                return windows.first(where: { $0.windowID == focusedID })
                            }
                            return windows.last ?? windows.first
                        }
                        return windows.only
                    }()

                    if let wid = targetWindowIDArg, approvalWindowOpt == nil {
                        let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
                        throw MCPError.invalidParams("Unknown window_id \(wid). Valid window IDs: \(validIDs)")
                    }
                    if !openInNewWindow, targetWindowIDArg == nil, windows.count != 1 {
                        throw MCPError.invalidParams(Self.bindContextWindowSelectionMessage)
                    }
                    guard let approvalWindow = approvalWindowOpt else {
                        throw MCPError.invalidParams("No windows available to create workspace. Open at least one window first.")
                    }

                    // Get client ID for approval
                    let clientID = invocationContext.metadata.clientName ?? "unknown-client"

                    // Request approval
                    let approvalResult = await WorkspaceApprovalManager.shared.requestCreateWorkspaceApproval(
                        clientID: clientID,
                        workspaceName: workspaceName,
                        windowID: approvalWindow.windowID
                    )

                    guard approvalResult.isApproved else {
                        throw MCPError.invalidRequest("Workspace creation was denied by the user.")
                    }

                    if openInNewWindow {
                        // Open a new window for the workspace
                        let newWindow: WindowState
                        do {
                            newWindow = try await routingService.openRoutingWindow()
                        } catch let error as WindowOpenError {
                            throw MCPError.internalError("Failed to open new window: \(error.localizedDescription)")
                        } catch {
                            throw MCPError.internalError("Failed to open new window: \(error)")
                        }

                        // Wait for initial workspace setup before creating
                        await newWindow.workspaceManager.awaitInitialized()

                        let created = try await Self.createWorkspaceForRouting(
                            workspaceManager: newWindow.workspaceManager,
                            name: workspaceName,
                            repoPaths: initialRepoPaths,
                            windowID: newWindow.windowID,
                            switchToCreated: switchToCreated,
                            openedNewWindow: true
                        )
                        let newWorkspace = created.workspace

                        // Bind only after confirmed creation and any requested activation.
                        do {
                            try await routingService.networkMgr.setActiveWindowForCurrentConnection(newWindow.windowID)
                        } catch {
                            throw MCPError.invalidRequest("Workspace \(newWorkspace.id) creation operation \(created.operationID) committed in new window \(newWindow.windowID), but connection binding failed: \(error.localizedDescription) No automatic close, rollback or deletion was performed.")
                        }

                        let summary = MCPWorkspaceSummary(
                            id: newWorkspace.id,
                            name: newWorkspace.name,
                            allRepoPaths: newWorkspace.repoPaths,
                            showingWindowIDs: switchToCreated ? [newWindow.windowID] : []
                        )

                        return ManageWorkspacesResponse(
                            action: "create",
                            workspaces: [summary],
                            status: "ok",
                            windowID: newWindow.windowID
                        )
                    }

                    let created = try await Self.createWorkspaceForRouting(
                        workspaceManager: approvalWindow.workspaceManager,
                        name: workspaceName,
                        repoPaths: initialRepoPaths,
                        windowID: approvalWindow.windowID,
                        switchToCreated: switchToCreated,
                        openedNewWindow: false
                    )
                    let newWorkspace = created.workspace

                    let summary = MCPWorkspaceSummary(
                        id: newWorkspace.id,
                        name: newWorkspace.name,
                        allRepoPaths: newWorkspace.repoPaths,
                        showingWindowIDs: switchToCreated ? [approvalWindow.windowID] : []
                    )

                    return ManageWorkspacesResponse(action: "create", workspaces: [summary], status: "ok")

                case "hide", "unhide":
                    guard let rawWorkspaceParam = args["workspace"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !rawWorkspaceParam.isEmpty
                    else {
                        throw MCPError.invalidParams("Missing required 'workspace' parameter (UUID or name) for '\(action)' action.")
                    }

                    let shouldHide = action == "hide"
                    let resolvedWorkspace = try await routingService.resolveWorkspaceForHiddenMutation(rawWorkspaceParam: rawWorkspaceParam, hidden: shouldHide)
                    guard !resolvedWorkspace.isSystemWorkspace else {
                        throw MCPError.invalidParams("Cannot \(action) system workspace '\(resolvedWorkspace.name)'.")
                    }
                    let mutationManagers = await MainActor.run {
                        routingService.windowStates.allWindows.map(\.workspaceManager)
                    }
                    guard let writerManager = mutationManagers.first else {
                        throw MCPError.invalidParams("No windows available to update workspace hidden state. Open at least one window first.")
                    }

                    let updatedWorkspace = try await writerManager.setWorkspaceHiddenFromSnapshot(resolvedWorkspace, hidden: shouldHide)
                    await MainActor.run {
                        for manager in mutationManagers {
                            manager.applyWorkspaceHiddenStateInMemory(
                                workspaceID: updatedWorkspace.id,
                                hidden: updatedWorkspace.isHiddenInMenus,
                                consolidatedIntoWorkspaceID: updatedWorkspace.consolidatedIntoWorkspaceID,
                                dateModified: updatedWorkspace.dateModified
                            )
                        }
                    }

                    let showingWindowIDs = await MainActor.run { () -> [Int] in
                        routingService.windowStates.allWindows.compactMap { window in
                            guard window.workspaceManager.activeWorkspace?.id == updatedWorkspace.id else { return nil }
                            return window.windowID
                        }.sorted()
                    }
                    let summary = MCPWorkspaceSummary(
                        id: updatedWorkspace.id,
                        name: updatedWorkspace.name,
                        allRepoPaths: updatedWorkspace.repoPaths,
                        showingWindowIDs: showingWindowIDs,
                        isHidden: updatedWorkspace.isHiddenInMenus
                    )
                    return ManageWorkspacesResponse(action: action, workspaces: [summary], status: "ok")

                case "delete":
                    // Delete a workspace
                    guard let rawWorkspaceParam = args["workspace"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !rawWorkspaceParam.isEmpty
                    else {
                        throw MCPError.invalidParams("Missing required 'workspace' parameter (UUID or name) for 'delete' action.")
                    }

                    let closeWindow = args["close_window"]?.boolValue ?? false
                    let includeHidden = args["include_hidden"]?.boolValue ?? false

                    // Determine target window
                    let targetWindowIDArg = args["window_id"]?.intValue
                    let windows = await MainActor.run { routingService.windowStates.allWindows }

                    let targetWindowOpt: WindowState? = if let wid = targetWindowIDArg {
                        windows.first(where: { $0.windowID == wid })
                    } else {
                        windows.only
                    }

                    if let wid = targetWindowIDArg, targetWindowOpt == nil {
                        let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
                        throw MCPError.invalidParams("Unknown window_id \(wid). Valid window IDs: \(validIDs)")
                    }
                    if targetWindowIDArg == nil, windows.count != 1 {
                        throw MCPError.invalidParams(Self.bindContextWindowSelectionMessage)
                    }
                    guard let targetWindow = targetWindowOpt else {
                        throw MCPError.invalidParams("No valid target window found")
                    }

                    let workspace = try await routingService.resolveWorkspaceForDelete(rawWorkspaceParam: rawWorkspaceParam, includeHidden: includeHidden)

                    await MainActor.run {
                        targetWindow.workspaceManager.reloadWorkspacesFromDisk()
                    }

                    let showingWindowIDs = await MainActor.run { () -> [Int] in
                        routingService.windowStates.allWindows.compactMap { window in
                            guard window.workspaceManager.activeWorkspace?.id == workspace.id else { return nil }
                            return window.windowID
                        }.sorted()
                    }

                    if closeWindow {
                        guard showingWindowIDs.contains(targetWindow.windowID) else {
                            let detail = showingWindowIDs.isEmpty
                                ? "Workspace '\(workspace.name)' is not active in any window."
                                : "Workspace '\(workspace.name)' is active in windows: \(showingWindowIDs.map(String.init).joined(separator: ", "))"
                            throw MCPError.invalidParams("close_window requires the workspace to be active in the target window. \(detail)")
                        }
                        if showingWindowIDs.count > 1 {
                            throw MCPError.invalidParams("Workspace '\(workspace.name)' is active in multiple windows: \(showingWindowIDs.map(String.init).joined(separator: ", ")). Close those windows or switch them away before deleting.")
                        }
                    } else {
                        let isActive = await MainActor.run {
                            targetWindow.workspaceManager.activeWorkspace?.id == workspace.id
                        }
                        if isActive {
                            throw MCPError.invalidParams("Cannot delete the currently active workspace. Switch to another workspace first.")
                        }
                    }

                    // Get client ID for approval
                    let clientID = invocationContext.metadata.clientName ?? "unknown-client"

                    // Request approval
                    let approvalResult = await WorkspaceApprovalManager.shared.requestDeleteWorkspaceApproval(
                        clientID: clientID,
                        workspaceName: workspace.name,
                        workspaceID: workspace.id,
                        windowID: targetWindow.windowID
                    )

                    guard approvalResult.isApproved else {
                        throw MCPError.invalidRequest("Workspace deletion was denied by the user.")
                    }

                    // Approval can outlive the original window or its workspace selection.
                    let stillEligible = await MainActor.run {
                        let windows = routingService.windowStates.allWindows
                        guard windows.contains(where: { $0 === targetWindow }), !targetWindow.isClosing else { return false }
                        let showing = windows.filter { $0.workspaceManager.activeWorkspaceID == workspace.id }
                        return closeWindow ? showing.only === targetWindow : showing.isEmpty
                    }
                    guard stillEligible else {
                        throw MCPError.invalidRequest("Workspace or window activity changed. Switch away and retry deletion.")
                    }
                    if closeWindow {
                        let switchResult = await targetWindow.workspaceManager.requestExitToEmptyWorkspace(
                            saveState: false,
                            reason: "mcpDeleteCloseWindow",
                            silent: true
                        )
                        if !switchResult.didSwitch {
                            throw MCPError.invalidRequest(switchResult.message ?? "Workspace switch was cancelled.")
                        }
                    }

                    guard await targetWindow.workspaceManager.deleteWorkspaceAsync(workspace) else {
                        throw MCPError.invalidRequest("Workspace deletion did not complete. Refresh the workspace list and retry.")
                    }

                    if closeWindow {
                        let authorization = Self.workspaceDeleteCloseAuthorization()
                        try await MainActor.run {
                            guard targetWindow.workspaceManager.activeWorkspaceID == nil else {
                                throw MCPError.invalidRequest("Workspace deleted. The target window changed and was left open.")
                            }
                            try routingService.windowStates.requestCloseWindow(
                                windowID: targetWindow.windowID,
                                authorization: authorization
                            )
                        }
                    }

                    return ManageWorkspacesResponse(
                        action: "delete",
                        workspaces: nil,
                        status: "ok",
                        closedWindowID: closeWindow ? targetWindow.windowID : nil
                    )

                case "add_folder":
                    // Add a folder to a workspace
                    // workspace param is optional - defaults to active workspace
                    let rawWorkspaceParam = args["workspace"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

                    guard let folderPath = args["folder_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !folderPath.isEmpty
                    else {
                        throw MCPError.invalidParams("Missing required 'folder_path' parameter for 'add_folder' action.")
                    }

                    // Validate folder exists
                    let folderURL = URL(fileURLWithPath: folderPath)
                    var isDirectory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: folderPath, isDirectory: &isDirectory),
                          isDirectory.boolValue
                    else {
                        throw MCPError.invalidParams("Folder does not exist or is not a directory: \(folderPath)")
                    }

                    // Determine target window
                    let targetWindowIDArg = args["window_id"]?.intValue
                    let windows = await MainActor.run { routingService.windowStates.allWindows }

                    let targetWindowOpt: WindowState? = if let wid = targetWindowIDArg {
                        windows.first(where: { $0.windowID == wid })
                    } else {
                        windows.only
                    }

                    if let wid = targetWindowIDArg, targetWindowOpt == nil {
                        let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
                        throw MCPError.invalidParams("Unknown window_id \(wid). Valid window IDs: \(validIDs)")
                    }
                    if targetWindowIDArg == nil, windows.count != 1 {
                        throw MCPError.invalidParams(Self.bindContextWindowSelectionMessage)
                    }
                    guard let targetWindow = targetWindowOpt else {
                        throw MCPError.invalidParams("No valid target window found")
                    }

                    // Resolve workspace: explicit param, or default to active workspace
                    var targetWorkspace: WorkspaceModel? = nil
                    if let param = rawWorkspaceParam, !param.isEmpty {
                        if let targetID = UUID(uuidString: param) {
                            targetWorkspace = await MainActor.run {
                                targetWindow.workspaceManager.workspace(withID: targetID)
                            }
                        } else {
                            targetWorkspace = await MainActor.run {
                                targetWindow.workspaceManager.workspaces.first(where: { $0.name == param })
                            }
                        }
                        guard targetWorkspace != nil else {
                            throw MCPError.invalidParams("Unknown workspace '\(param)'")
                        }
                    } else {
                        // Default to active workspace
                        targetWorkspace = await MainActor.run {
                            targetWindow.workspaceManager.activeWorkspace
                        }
                        guard targetWorkspace != nil else {
                            throw MCPError.invalidParams("No active workspace in this window. Use manage_workspaces action='list' to see available workspaces, then action='switch' to load one.")
                        }
                    }

                    let workspace = targetWorkspace!
                    try Self.validateAddFolderWorkspace(workspace)

                    // Get client ID for approval
                    let clientID = invocationContext.metadata.clientName ?? "unknown-client"

                    // Request approval
                    let approvalResult = await WorkspaceApprovalManager.shared.requestAddFolderApproval(
                        clientID: clientID,
                        folderPath: folderPath,
                        workspaceName: workspace.name,
                        workspaceID: workspace.id,
                        windowID: targetWindow.windowID
                    )

                    guard approvalResult.isApproved else {
                        throw MCPError.invalidRequest("Folder addition was denied by the user.")
                    }

                    // Add the folder to the workspace
                    do {
                        try await targetWindow.workspaceManager.addFolder(folderURL, to: workspace)
                    } catch {
                        if let addError = error as? WorkspaceManagerViewModel.AddFolderError {
                            throw MCPError.invalidParams(addError.agentMessage)
                        }
                        throw MCPError.internalError("Failed to add folder: \(error.localizedDescription)")
                    }

                    // Return updated workspace info
                    let updatedWorkspace = await MainActor.run {
                        targetWindow.workspaceManager.workspace(withID: workspace.id)
                    }

                    if let updated = updatedWorkspace {
                        let summary = MCPWorkspaceSummary(
                            id: updated.id,
                            name: updated.name,
                            allRepoPaths: updated.repoPaths,
                            showingWindowIDs: [],
                            isHidden: updated.isHiddenInMenus
                        )
                        return ManageWorkspacesResponse(action: "add_folder", workspaces: [summary], status: "ok")
                    }

                    return ManageWorkspacesResponse(action: "add_folder", workspaces: nil, status: "ok")

                case "remove_folder":
                    // Remove a folder from a workspace
                    // workspace param is optional - defaults to active workspace
                    let rawWorkspaceParam = args["workspace"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

                    guard let folderPath = args["folder_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !folderPath.isEmpty
                    else {
                        throw MCPError.invalidParams("Missing required 'folder_path' parameter for 'remove_folder' action.")
                    }

                    // Determine target window
                    let targetWindowIDArg = args["window_id"]?.intValue
                    let windows = await MainActor.run { routingService.windowStates.allWindows }

                    let targetWindowOpt: WindowState? = if let wid = targetWindowIDArg {
                        windows.first(where: { $0.windowID == wid })
                    } else {
                        windows.only
                    }

                    if let wid = targetWindowIDArg, targetWindowOpt == nil {
                        let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
                        throw MCPError.invalidParams("Unknown window_id \(wid). Valid window IDs: \(validIDs)")
                    }
                    if targetWindowIDArg == nil, windows.count != 1 {
                        throw MCPError.invalidParams(Self.bindContextWindowSelectionMessage)
                    }
                    guard let targetWindow = targetWindowOpt else {
                        throw MCPError.invalidParams("No valid target window found")
                    }

                    // Resolve workspace: explicit param, or default to active workspace
                    var targetWorkspace: WorkspaceModel? = nil
                    if let param = rawWorkspaceParam, !param.isEmpty {
                        if let targetID = UUID(uuidString: param) {
                            targetWorkspace = await MainActor.run {
                                targetWindow.workspaceManager.workspace(withID: targetID)
                            }
                        } else {
                            targetWorkspace = await MainActor.run {
                                targetWindow.workspaceManager.workspaces.first(where: { $0.name == param })
                            }
                        }
                        guard targetWorkspace != nil else {
                            throw MCPError.invalidParams("Unknown workspace '\(param)'")
                        }
                    } else {
                        // Default to active workspace
                        targetWorkspace = await MainActor.run {
                            targetWindow.workspaceManager.activeWorkspace
                        }
                        guard targetWorkspace != nil else {
                            throw MCPError.invalidParams("No active workspace in this window. Use manage_workspaces action='list' to see available workspaces, then action='switch' to load one.")
                        }
                    }

                    let workspace = targetWorkspace!

                    // Verify folder is in the workspace
                    let normalizedPath = (folderPath as NSString).standardizingPath
                    let folderInWorkspace = workspace.repoPaths.contains { path in
                        let normalized = (path as NSString).standardizingPath
                        return normalized.caseInsensitiveCompare(normalizedPath) == .orderedSame
                    }

                    guard folderInWorkspace else {
                        throw MCPError.invalidParams("Folder '\(folderPath)' is not in workspace '\(workspace.name)'")
                    }

                    // Get client ID for approval
                    let clientID = invocationContext.metadata.clientName ?? "unknown-client"

                    // Request approval
                    let approvalResult = await WorkspaceApprovalManager.shared.requestRemoveFolderApproval(
                        clientID: clientID,
                        folderPath: folderPath,
                        workspaceName: workspace.name,
                        workspaceID: workspace.id,
                        windowID: targetWindow.windowID
                    )

                    guard approvalResult.isApproved else {
                        throw MCPError.invalidRequest("Folder removal was denied by the user.")
                    }

                    // Remove the folder from the workspace
                    await targetWindow.workspaceManager.removeFolder(folderPath, from: workspace)

                    // Return updated workspace info
                    let updatedWorkspace = await MainActor.run {
                        targetWindow.workspaceManager.workspace(withID: workspace.id)
                    }

                    if let updated = updatedWorkspace {
                        let summary = MCPWorkspaceSummary(
                            id: updated.id,
                            name: updated.name,
                            allRepoPaths: updated.repoPaths,
                            showingWindowIDs: [],
                            isHidden: updated.isHiddenInMenus
                        )
                        return ManageWorkspacesResponse(action: "remove_folder", workspaces: [summary], status: "ok")
                    }

                    return ManageWorkspacesResponse(action: "remove_folder", workspaces: nil, status: "ok")

                case "list_tabs":
                    let targetWindow = try await routingService.resolveTargetWindow(windowID: args["window_id"]?.intValue)
                    let connectionID = invocationContext.connectionID
                    let (workspace, activeTabID, tabs, boundTabID): (WorkspaceModel?, UUID?, [ComposeTabState], UUID?) = await MainActor.run {
                        let workspace = targetWindow.workspaceManager.activeWorkspace
                        return (
                            workspace,
                            workspace?.activeComposeTabID,
                            workspace?.composeTabs ?? [],
                            targetWindow.mcpServer.boundTabID(route: targetWindow.mcpServer.routeResources, forConnection: connectionID)
                        )
                    }

                    guard let workspace else {
                        throw MCPError.invalidParams("No active workspace loaded in this window. Use manage_workspaces action='list' to see available workspaces, then action='switch' to load one.")
                    }

                    let summaries = await MainActor.run {
                        tabs.map {
                            routingService.makeComposeTabSummary(
                                tab: $0,
                                workspace: workspace,
                                windowID: targetWindow.windowID,
                                activeTabID: activeTabID,
                                boundTabID: boundTabID
                            )
                        }
                    }
                    return ManageWorkspacesResponse(action: "list_tabs", workspaces: nil, tabs: summaries, status: "ok")

                case "select_tab":
                    guard let rawTabParam = args["tab"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !rawTabParam.isEmpty
                    else {
                        throw MCPError.invalidParams("Missing required 'tab' parameter (UUID or name) for 'select_tab' action.")
                    }

                    let targetWindow = try await routingService.resolveTargetWindow(windowID: args["window_id"]?.intValue)
                    let shouldFocus = args["focus"]?.boolValue ?? false
                    let connectionID = invocationContext.connectionID
                    let clientName = invocationContext.metadata.clientName
                    let (workspace, tabs): (WorkspaceModel?, [ComposeTabState]) = await MainActor.run {
                        let workspace = targetWindow.workspaceManager.activeWorkspace
                        return (workspace, workspace?.composeTabs ?? [])
                    }

                    guard let workspace else {
                        throw MCPError.invalidParams("No active workspace loaded in this window. Use manage_workspaces action='list' to see available workspaces, then action='switch' to load one.")
                    }
                    guard let connectionID else {
                        throw MCPError.internalError("No active connection context")
                    }

                    let tab = try await MainActor.run {
                        try routingService.resolveComposeTab(rawTabParam: rawTabParam, tabs: tabs)
                    }

                    try await routingService.networkMgr.setActiveWindowForCurrentConnection(targetWindow.windowID)
                    try await MainActor.run {
                        try targetWindow.mcpServer.bindTabForConnection(
                            route: targetWindow.mcpServer.routeResources,
                            connectionID: connectionID,
                            clientName: clientName,
                            tabID: tab.id,
                            workspaceID: workspace.id,
                            windowID: targetWindow.windowID
                        )
                    }

                    if shouldFocus {
                        await targetWindow.promptManager.switchComposeTab(tab.id, focusIntent: .preservesLiveText)
                    }

                    return ManageWorkspacesResponse(action: "select_tab", workspaces: nil, status: "ok")

                case "create_tab":
                    let targetWindow = try await routingService.resolveTargetWindow(windowID: args["window_id"]?.intValue)
                    let connectionID = invocationContext.connectionID
                    let clientName = invocationContext.metadata.clientName
                    let mode = args["mode"]?.stringValue?.lowercased() ?? "blank"
                    let shouldBind = args["bind"]?.boolValue ?? true
                    let shouldFocus = args["focus"]?.boolValue ?? false
                    let requestedName = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

                    let (workspace, activeTabID, tabs, boundTabID): (WorkspaceModel?, UUID?, [ComposeTabState], UUID?) = await MainActor.run {
                        let workspace = targetWindow.workspaceManager.activeWorkspace
                        return (
                            workspace,
                            workspace?.activeComposeTabID,
                            workspace?.composeTabs ?? [],
                            targetWindow.mcpServer.boundTabID(route: targetWindow.mcpServer.routeResources, forConnection: connectionID)
                        )
                    }

                    guard let workspace else {
                        throw MCPError.invalidParams("No active workspace loaded in this window. Use manage_workspaces action='list' to see available workspaces, then action='switch' to load one.")
                    }

                    let newTab: ComposeTabState
                    switch mode {
                    case "blank":
                        guard let created = await targetWindow.promptManager.createBackgroundComposeTab(strategy: .blank, name: requestedName) else {
                            throw MCPError.internalError("Failed to create compose tab")
                        }
                        newTab = created
                    case "fork":
                        let sourceRaw = args["source_tab"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let sourceTab: ComposeTabState
                        if let sourceRaw, !sourceRaw.isEmpty {
                            sourceTab = try await MainActor.run {
                                try routingService.resolveComposeTab(rawTabParam: sourceRaw, tabs: tabs)
                            }
                        } else if let boundTabID, let boundTab = tabs.first(where: { $0.id == boundTabID }) {
                            sourceTab = boundTab
                        } else if let activeTabID, let activeTab = tabs.first(where: { $0.id == activeTabID }) {
                            sourceTab = activeTab
                        } else {
                            throw MCPError.invalidParams("create_tab mode='fork' requires a source tab or an active/bound tab")
                        }
                        guard let created = await targetWindow.promptManager.createBackgroundForkComposeTab(sourceTabID: sourceTab.id, named: requestedName) else {
                            throw MCPError.internalError("Failed to fork compose tab")
                        }
                        newTab = created
                    default:
                        throw MCPError.invalidParams("Unsupported create_tab mode '\(mode)'. Use 'blank' or 'fork'.")
                    }

                    try await routingService.networkMgr.setActiveWindowForCurrentConnection(targetWindow.windowID)

                    if shouldBind, let connectionID {
                        try await MainActor.run {
                            try targetWindow.mcpServer.bindTabForConnection(
                                route: targetWindow.mcpServer.routeResources,
                                connectionID: connectionID,
                                clientName: clientName,
                                tabID: newTab.id,
                                workspaceID: workspace.id,
                                windowID: targetWindow.windowID
                            )
                        }
                    }

                    if shouldFocus {
                        await targetWindow.promptManager.switchComposeTab(newTab.id, focusIntent: .preservesLiveText)
                    }

                    let summary = await MainActor.run {
                        routingService.makeComposeTabSummary(
                            tab: newTab,
                            workspace: workspace,
                            windowID: targetWindow.windowID,
                            activeTabID: shouldFocus ? newTab.id : activeTabID,
                            boundTabID: shouldBind ? newTab.id : boundTabID
                        )
                    }
                    return ManageWorkspacesResponse(action: "create_tab", workspaces: nil, tabs: [summary], status: "ok")

                case "close_tab":
                    let rawTabParam = args["tab"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let contextID = try Self.parseContextID(args["context_id"], action: "close_tab")

                    let targetWindow = try await routingService.resolveTargetWindow(windowID: args["window_id"]?.intValue)
                    let allowActive = args["allow_active"]?.boolValue ?? false
                    let connectionID = invocationContext.connectionID
                    let (workspace, activeTabID, tabs, boundTabID): (WorkspaceModel?, UUID?, [ComposeTabState], UUID?) = await MainActor.run {
                        let workspace = targetWindow.workspaceManager.activeWorkspace
                        return (
                            workspace,
                            workspace?.activeComposeTabID,
                            workspace?.composeTabs ?? [],
                            targetWindow.mcpServer.boundTabID(route: targetWindow.mcpServer.routeResources, forConnection: connectionID)
                        )
                    }

                    guard let workspace, !tabs.isEmpty else {
                        throw MCPError.invalidParams("No active workspace with compose tabs loaded in this window. Use manage_workspaces action='list' to see available workspaces, then action='switch' to load one.")
                    }

                    let tab = try await MainActor.run {
                        try routingService.resolveComposeTab(
                            rawTabParam: rawTabParam,
                            contextID: contextID,
                            tabs: tabs,
                            action: "close_tab"
                        )
                    }
                    guard tabs.count > 1 else {
                        throw MCPError.invalidParams("Cannot close the last remaining compose tab.")
                    }
                    if activeTabID == tab.id, !allowActive {
                        throw MCPError.invalidParams("Refusing to close the active visible tab. Pass allow_active=true to close it explicitly.")
                    }

                    let liveRunIDs = await MainActor.run {
                        targetWindow.mcpServer.runRouteBindings.liveRunIDsBound(toTabID: tab.id)
                    }
                    if !liveRunIDs.isEmpty {
                        let joined = liveRunIDs.map(\.uuidString).joined(separator: ", ")
                        throw MCPError.invalidParams("Refusing to close tab '\(tab.name)' because it has live bound runs: \(joined)")
                    }

                    let summary = await MainActor.run {
                        routingService.makeComposeTabSummary(
                            tab: tab,
                            workspace: workspace,
                            windowID: targetWindow.windowID,
                            activeTabID: activeTabID,
                            boundTabID: boundTabID
                        )
                    }

                    let callerID = await targetWindow.mcpServer.resolveSpawnParentSessionID(
                        route: targetWindow.mcpServer.routeResources,
                        metadata: invocationContext.metadata,
                        targetWindow: targetWindow
                    )
                    await targetWindow.promptManager.closeComposeTab(tab.id, deletionOrigin: .mcpClient(callerID))

                    return ManageWorkspacesResponse(action: "close_tab", workspaces: nil, tabs: [summary], status: "ok")

                default:
                    throw MCPError.invalidParams("Unsupported action '\(action)'. Use 'list', 'switch', 'create', 'hide', 'unhide', 'delete', 'add_folder', 'remove_folder', 'list_tabs', 'select_tab', 'create_tab', or 'close_tab'.")
                }
            }
        )

        // Update the cache with the new tools
        await toolsCache.update(newTools)
    }
}

private extension Array {
    var only: Element? {
        count == 1 ? first : nil
    }
}
