import Foundation
import JSONSchema
import MCP
import Ontology
import os
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptMCPServer
import RepoPromptShared
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

#if DEBUG
    func routingLog(_ message: @autoclosure () -> String) {
        // print("[WindowRouting] \(message())")
    }
#else
    func routingLog(_ message: @autoclosure () -> String) {}
#endif

public typealias MCPWorkspaceSummary = RepoPromptShared.MCPWorkspaceSummary

public typealias MCPComposeTabSummary = RepoPromptShared.MCPComposeTabSummary

public typealias ManageWorkspacesResponse = RepoPromptShared.ManageWorkspacesResponse

public typealias MCPBindContextWorkspaceSummary = RepoPromptShared.MCPBindContextWorkspaceSummary

public typealias MCPBindContextTabSummary = RepoPromptShared.MCPBindContextTabSummary

public typealias MCPBindContextWindowSummary = RepoPromptShared.MCPBindContextWindowSummary

public typealias MCPBindContextBindingSummary = RepoPromptShared.MCPBindContextBindingSummary

public typealias BindContextResponse = RepoPromptShared.BindContextResponse

// Global service exposing bind_context and workspace/tab lifecycle helpers.
//
// # Tools
// • bind_context      – list, inspect, and bind sticky window/tab context.
// • manage_workspaces – manage workspaces and compose-tab lifecycle across windows.
//
// # Hidden Parameter Semantics
// All MCP tools support hidden routing parameters that are extracted and stripped
// before the tool receives its arguments. These parameters control window and tab
// routing for the call:
//
// ## `_windowID` (Int)
// Explicit per-call window override. When provided:
// - Always takes precedence over existing connection→window mappings
// - Updates the connection's preferred window for future calls
// - Returns an error if the window doesn't exist or has MCP disabled
//
// ## `_tabID` (UUID)
// Binds the connection to a specific compose tab:
// - Evaluated after the final window is determined
// - Tab must exist in the target window's active workspace
// - Returns detailed error if tab not found, including window context
// - Persists for subsequent calls until explicitly changed
//
// # Routing Priority Order
// 1. `_windowID` (explicit override)
// 2. Existing connection→window mapping
// 3. Client name reuse (same client, different connection)
// 4. Persisted routing (token-backed sessions)
// 5. Auto-route to active window (single-window mode)

/// Simple actor for thread-safe tools storage
actor ToolsCache {
    var tools: [Tool] = []

    func update(_ newTools: [Tool]) {
        tools = newTools
    }

    func get() -> [Tool] {
        #if DEBUG || EDIT_FLOW_PERF
            let actorBodyState = EditFlowPerf.begin(EditFlowPerf.Stage.MCPToolCall.serviceToolLookupWindowRoutingToolsCacheActorBody)
            defer { EditFlowPerf.end(EditFlowPerf.Stage.MCPToolCall.serviceToolLookupWindowRoutingToolsCacheActorBody, actorBodyState) }
        #endif
        return tools
    }
}

private extension Array {
    var only: Element? {
        count == 1 ? first : nil
    }
}

@MainActor
final class WindowRoutingService: Service {
    let domainRegistrationID = MCPDomainToolRegistrationID()

    @MainActor
    private final class AgentWorkspaceOpen {
        let destination: WorkspaceModel.AgentOpenDestination

        let agentFolder: DomainWorkspaceAuthorityClient.AgentFolder?

        init(destination: WorkspaceModel.AgentOpenDestination, agentFolder: DomainWorkspaceAuthorityClient.AgentFolder?) {
            self.destination = destination
            self.agentFolder = agentFolder
        }

        let requestID = UUID()
        let confirmationDeadline = ContinuousClock.now + .seconds(15)
        var windowID: Int?
        weak var window: WindowState?
        var reusedWindow = false
        var settlementWatchdog: Task<Void, Never>?
        var result: AgentWorkspaceOpenResult? {
            didSet {
                guard let result else { return }
                for waiter in waiters.values {
                    waiter.yield(result)
                    waiter.finish()
                }
                waiters.removeAll()
            }
        }

        private var waiters: [UUID: AsyncStream<AgentWorkspaceOpenResult>.Continuation] = [:]

        func waitForConfirmation() async throws -> AgentWorkspaceOpenResult {
            try Task.checkCancellation()
            if let result { return result }
            guard ContinuousClock.now < confirmationDeadline else { return .unconfirmed(windowID) }
            let id = UUID()
            let (stream, continuation) = AsyncStream<AgentWorkspaceOpenResult>.makeStream()
            waiters[id] = continuation
            let deadline = confirmationDeadline
            let timeout = Task {
                try? await ContinuousClock().sleep(until: deadline)
                continuation.finish()
            }
            defer {
                timeout.cancel()
                waiters.removeValue(forKey: id)
            }
            for await result in stream {
                try Task.checkCancellation()
                return result
            }
            try Task.checkCancellation()
            return .unconfirmed(windowID)
        }
    }

    enum AgentWorkspaceOpenResult: Equatable {
        case opened(Int)
        case alreadyOpen(Int)
        case failed
        case ineligible
        case unconfirmed(Int?)

        /// A shared opener can settle before the joining caller finishes checking its folder.
        /// Only the window that actually opened may confirm the request after that suspension.
        @MainActor
        func confirmingDestination(
            joining: Bool,
            destinationIsCurrent: (Int) async -> Bool,
            canDispatch: () -> Bool,
            readyWindowID: (Int) -> Int?
        ) async throws -> Self {
            try Task.checkCancellation()
            guard canDispatch() else { return .ineligible }
            switch self {
            case let .opened(id), let .alreadyOpen(id):
                let valid = joining ? await destinationIsCurrent(id) : true
                try Task.checkCancellation()
                guard canDispatch() else { return .ineligible }
                guard valid, readyWindowID(id) == id else { return .unconfirmed(id) }
                return joining ? .alreadyOpen(id) : self
            case .ineligible, .failed, .unconfirmed:
                return self
            }
        }
    }

    private var agentWorkspaceOpens: [UUID: AgentWorkspaceOpen] = [:]

    nonisolated static func validateAddFolderWorkspace(_ workspace: WorkspaceModel) throws {
        guard workspace.isSystemWorkspace == false else {
            throw MCPError.invalidParams("Cannot add folders to system workspace '\(workspace.name)'. Create or switch to a regular workspace first.")
        }
    }

    nonisolated static func workspaceDeleteCloseAuthorization() -> WindowCloseAuthorization {
        WindowCloseAuthorization(
            source: .workspaceDelete,
            bypassConfirmation: true,
            bypassBackgroundPreservation: true
        )
    }

    nonisolated static func shouldBindConnectionAfterStandardWorkspaceSwitch(explicitWindowIDProvided: Bool) -> Bool {
        explicitWindowIDProvided
    }

    /// A synchronous local model is not a create receipt, even when no switch was requested.
    static func createWorkspaceForRouting(
        workspaceManager: WorkspaceManagerViewModel,
        name: String,
        repoPaths: [String],
        windowID: Int,
        switchToCreated: Bool,
        openedNewWindow: Bool
    ) async throws -> (workspace: WorkspaceModel, operationID: UUID) {
        let windowNote = openedNewWindow
            ? " A new window \(windowID) was opened before creation; this failure does not confirm a loaded workspace. No automatic close was performed."
            : ""
        let creation: PendingPersistentWorkspaceCreation
        do {
            try Task.checkCancellation()
            creation = try workspaceManager.createPersistentWorkspace(name: name, repoPaths: repoPaths, savedInLibrary: false)
        } catch {
            throw MCPError.invalidRequest("Workspace creation could not start in window \(windowID): \(error.localizedDescription)\(windowNote)")
        }

        var creationCommitted = false
        do {
            let workspace = try await creation.publishedWorkspace()
            creationCommitted = true
            try Task.checkCancellation()
            if switchToCreated {
                let switchResult = await workspaceManager.requestWorkspaceSwitch(to: workspace, saveState: true)
                guard switchResult.didSwitch else {
                    throw MCPError.invalidRequest(switchResult.message ?? "Workspace switch was cancelled.")
                }
            }
            try Task.checkCancellation()
            return (workspace, creation.operationID)
        } catch {
            let state = creationCommitted
                ? "Workspace creation committed, but the create request did not complete. Activation is not acknowledged by this response."
                : "Workspace creation was not confirmed; it may have committed. Activation was not attempted."
            throw MCPError.invalidRequest(
                "\(state) Workspace \(creation.workspaceID), creation operation \(creation.operationID), window \(windowID). Original failure: \(error.localizedDescription) No automatic rollback or deletion was performed.\(windowNote)"
            )
        }
    }

    // ---------------------------------------------------------------------

    // MARK: Stored references

    // ---------------------------------------------------------------------
    let windowStates: WindowStatesManager
    let networkMgr: ServerNetworkManager
    let setActiveWindowForCurrentConnection: (@Sendable (Int) async throws -> Void)?

    /// Thread-safe tools storage. Routing definitions are static in M1; disabled-tool
    /// filtering and window selection are applied from live state outside this cache.
    let toolsCache = ToolsCache()

    // ---------------------------------------------------------------------

    // MARK: Init & registration

    /// ---------------------------------------------------------------------
    init(
        windowStates: WindowStatesManager,
        networkMgr: ServerNetworkManager,
        setActiveWindowForCurrentConnection: (@Sendable (Int) async throws -> Void)? = nil
    ) {
        self.windowStates = windowStates
        self.networkMgr = networkMgr
        self.setActiveWindowForCurrentConnection = setActiveWindowForCurrentConnection
    }

    /// Materializes the static M1 routing definitions without publishing them.
    /// The process composition batches this service with the other application
    /// service so registration and availability become visible atomically.
    @MainActor
    func prepareDomainTools() async {
        await updateCachedTools()
    }

    /// Materializes and registers the static M1 routing definitions. The process
    /// composition owns the returned handle; constructing a service is inert.
    @MainActor
    @discardableResult
    func registerDomainTools() async throws -> MCPDomainToolRegistrationResult {
        await prepareDomainTools()
        return try await AppDomainRuntimeComposition.shared.register(self)
    }

    // ---------------------------------------------------------------------

    // MARK: Workspace Resolution Helpers

    // ---------------------------------------------------------------------

    private enum WorkspaceReferenceMode {
        case visibleNameByDefault(action: String, includeHidden: Bool)
        case hide
        case unhide
    }

    nonisolated static func workspaceInventoryModels(
        _ workspaces: [WorkspaceModel],
        authorityIncompleteWorkspaceIDs: Set<UUID>,
        includeHidden: Bool
    ) -> [WorkspaceModel] {
        workspaces.compactMap { workspace in
            var presented = workspace
            if authorityIncompleteWorkspaceIDs.contains(presented.id) {
                presented.isHiddenInMenus = true
            }
            return includeHidden || !presented.isHiddenInMenus ? presented : nil
        }
    }

    func loadWorkspaceInventorySnapshot(
        from referenceManager: WorkspaceManagerViewModel,
        includeHidden: Bool
    ) async -> [WorkspaceModel] {
        let workspaces = await referenceManager.loadWorkspaceSnapshotFromDisk()
        let incompleteIDs = await MainActor.run {
            referenceManager.pendingConsolidatedRestoreIDs
        }
        return Self.workspaceInventoryModels(
            workspaces,
            authorityIncompleteWorkspaceIDs: incompleteIDs,
            includeHidden: includeHidden
        )
    }

    private func loadWorkspaceDiskSnapshot() async throws -> [WorkspaceModel] {
        guard let referenceManager = await MainActor.run(body: {
            self.windowStates.allWindows.first?.workspaceManager
        }) else {
            throw MCPError.invalidParams("No windows available to load workspace list. Open at least one window first.")
        }
        return await loadWorkspaceInventorySnapshot(
            from: referenceManager,
            includeHidden: true
        )
    }

    private nonisolated static func availableWorkspaceSuggestion(_ workspaces: [WorkspaceModel], includeHidden: Bool) -> String {
        let availableNames = workspaces
            .filter { !$0.isSystemWorkspace && (includeHidden || !$0.isHiddenInMenus) }
            .map { workspace in
                workspace.isHiddenInMenus ? "\(workspace.name) (hidden)" : workspace.name
            }
            .sorted()
        return availableNames.isEmpty
            ? "No workspaces exist. Use action 'create' to create one."
            : "Available workspaces: \(availableNames.joined(separator: ", "))"
    }

    private nonisolated static func ambiguousWorkspaceMessage(name: String, matches: [WorkspaceModel]) -> String {
        let ids = matches
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map { "\($0.name) (\($0.id.uuidString)\($0.isHiddenInMenus ? ", hidden" : ""))" }
            .joined(separator: ", ")
        return "Workspace name '\(name)' matches multiple workspaces: \(ids). Use a workspace UUID."
    }

    private nonisolated static func resolveWorkspaceReference(
        _ rawWorkspaceParam: String,
        in diskWorkspaces: [WorkspaceModel],
        mode: WorkspaceReferenceMode
    ) throws -> WorkspaceModel {
        if let targetID = UUID(uuidString: rawWorkspaceParam) {
            if let found = diskWorkspaces.first(where: { $0.id == targetID }) {
                return found
            }
            throw MCPError.invalidParams("Unknown workspace id '\(rawWorkspaceParam)'")
        }

        let name = rawWorkspaceParam
        let nameMatches = diskWorkspaces.filter { $0.name == name }
        let visibleMatches = nameMatches.filter { !$0.isHiddenInMenus }
        let hiddenMatches = nameMatches.filter(\.isHiddenInMenus)

        switch mode {
        case let .visibleNameByDefault(action, includeHidden):
            if includeHidden {
                guard nameMatches.count != 1 else { return nameMatches[0] }
                if nameMatches.count > 1 {
                    throw MCPError.invalidParams(ambiguousWorkspaceMessage(name: name, matches: nameMatches))
                }
            } else {
                if visibleMatches.count == 1 {
                    return visibleMatches[0]
                }
                if visibleMatches.count > 1 {
                    throw MCPError.invalidParams(ambiguousWorkspaceMessage(name: name, matches: visibleMatches))
                }
                if !hiddenMatches.isEmpty {
                    throw MCPError.invalidParams("Workspace '\(name)' is hidden and is excluded from name-based \(action) by default. Use include_hidden=true or address it by UUID.")
                }
            }
            throw MCPError.invalidParams("Unknown workspace name '\(name)'. \(availableWorkspaceSuggestion(diskWorkspaces, includeHidden: includeHidden))")

        case .hide:
            if visibleMatches.count == 1 { return visibleMatches[0] }
            if visibleMatches.count > 1 {
                throw MCPError.invalidParams(ambiguousWorkspaceMessage(name: name, matches: visibleMatches))
            }
            if hiddenMatches.count == 1 { return hiddenMatches[0] }
            if hiddenMatches.count > 1 {
                throw MCPError.invalidParams(ambiguousWorkspaceMessage(name: name, matches: hiddenMatches))
            }
            throw MCPError.invalidParams("Unknown workspace name '\(name)'. \(availableWorkspaceSuggestion(diskWorkspaces, includeHidden: true))")

        case .unhide:
            guard nameMatches.count != 1 else { return nameMatches[0] }
            if nameMatches.count > 1 {
                throw MCPError.invalidParams(ambiguousWorkspaceMessage(name: name, matches: nameMatches))
            }
            throw MCPError.invalidParams("Unknown workspace name '\(name)'. \(availableWorkspaceSuggestion(diskWorkspaces, includeHidden: true))")
        }
    }

    func resolveWorkspaceForSwitch(rawWorkspaceParam: String, includeHidden: Bool) async throws -> WorkspaceModel {
        let diskWorkspaces = try await loadWorkspaceDiskSnapshot()
        return try Self.resolveWorkspaceReference(
            rawWorkspaceParam,
            in: diskWorkspaces,
            mode: .visibleNameByDefault(action: "switch", includeHidden: includeHidden)
        )
    }

    func resolveWorkspaceForDelete(rawWorkspaceParam: String, includeHidden: Bool) async throws -> WorkspaceModel {
        let diskWorkspaces = try await loadWorkspaceDiskSnapshot()
        return try Self.resolveWorkspaceReference(
            rawWorkspaceParam,
            in: diskWorkspaces,
            mode: .visibleNameByDefault(action: "delete", includeHidden: includeHidden)
        )
    }

    func resolveWorkspaceForHiddenMutation(rawWorkspaceParam: String, hidden: Bool) async throws -> WorkspaceModel {
        let diskWorkspaces = try await loadWorkspaceDiskSnapshot()
        return try Self.resolveWorkspaceReference(
            rawWorkspaceParam,
            in: diskWorkspaces,
            mode: hidden ? .hide : .unhide
        )
    }

    nonisolated static func test_resolveWorkspaceReference(
        _ rawWorkspaceParam: String,
        workspaces: [WorkspaceModel],
        includeHiddenForName: Bool,
        action: String = "switch"
    ) throws -> WorkspaceModel {
        try resolveWorkspaceReference(
            rawWorkspaceParam,
            in: workspaces,
            mode: .visibleNameByDefault(action: action, includeHidden: includeHiddenForName)
        )
    }

    nonisolated static func test_resolveWorkspaceHiddenMutationReference(
        _ rawWorkspaceParam: String,
        workspaces: [WorkspaceModel],
        hidden: Bool
    ) throws -> WorkspaceModel {
        try resolveWorkspaceReference(
            rawWorkspaceParam,
            in: workspaces,
            mode: hidden ? .hide : .unhide
        )
    }

    @MainActor
    func resolveTargetWindowSync(windowID: Int?) throws -> WindowState {
        let windows = windowStates.allWindows
        let targetWindow: WindowState? = if let windowID {
            windows.first(where: { $0.windowID == windowID })
        } else {
            windows.only
        }

        if let windowID, targetWindow == nil {
            let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
            throw MCPError.invalidParams("Unknown window_id \(windowID). Valid window IDs: \(validIDs)")
        }
        if windowID == nil, windows.count != 1 {
            throw MCPError.invalidParams(Self.bindContextWindowSelectionMessage)
        }
        guard let targetWindow else {
            throw MCPError.invalidParams("No valid target window found")
        }
        return targetWindow
    }

    @MainActor
    func resolveTargetWindowAndWorkspace(
        windowID: Int?,
        rawWorkspaceParam: String?
    ) throws -> (window: WindowState, workspace: WorkspaceModel) {
        let targetWindow = try resolveTargetWindowSync(windowID: windowID)
        let targetWorkspace: WorkspaceModel?
        if let param = rawWorkspaceParam, !param.isEmpty {
            if let targetID = UUID(uuidString: param) {
                targetWorkspace = targetWindow.workspaceManager.workspace(withID: targetID)
            } else {
                targetWorkspace = targetWindow.workspaceManager.workspaces.first(where: { $0.name == param })
            }
            guard let targetWorkspace else {
                throw MCPError.invalidParams("Unknown workspace '\(param)'")
            }
            return (targetWindow, targetWorkspace)
        }
        guard let activeWorkspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace in this window. Use manage_workspaces action='list' to see available workspaces, then action='switch' to load one.")
        }
        return (targetWindow, activeWorkspace)
    }

    func resolveTargetWindow(windowID: Int?) async throws -> WindowState {
        try await MainActor.run {
            try self.resolveTargetWindowSync(windowID: windowID)
        }
    }

    nonisolated func resolveComposeTab(rawTabParam: String, tabs: [ComposeTabState]) throws -> ComposeTabState {
        if let tabID = UUID(uuidString: rawTabParam),
           let exactIDMatch = tabs.first(where: { $0.id == tabID })
        {
            return exactIDMatch
        }

        if let exact = tabs.first(where: { $0.name == rawTabParam }) {
            return exact
        }

        let lowerParam = rawTabParam.lowercased()
        let caseInsensitiveMatches = tabs.filter { $0.name.lowercased() == lowerParam }
        if caseInsensitiveMatches.count == 1, let match = caseInsensitiveMatches.first {
            return match
        }

        let prefixMatches = tabs.filter { $0.name.lowercased().hasPrefix(lowerParam) }
        if prefixMatches.count == 1, let match = prefixMatches.first {
            return match
        }

        let availableNames = tabs.map(\.name).joined(separator: ", ")
        throw MCPError.invalidParams("Unknown compose tab '\(rawTabParam)'. Available tabs: \(availableNames)")
    }

    nonisolated static func parseContextID(_ value: Value?, action: String) throws -> UUID? {
        guard let raw = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        guard let contextID = UUID(uuidString: raw) else {
            throw MCPError.invalidParams("Invalid context_id '\(raw)' for \(action). Expected a UUID.")
        }
        return contextID
    }

    nonisolated func resolveComposeTab(
        rawTabParam: String?,
        contextID: UUID?,
        tabs: [ComposeTabState],
        action: String
    ) throws -> ComposeTabState {
        if let contextID {
            if let rawTabParam, !rawTabParam.isEmpty {
                let tabFromRaw = try resolveComposeTab(rawTabParam: rawTabParam, tabs: tabs)
                guard tabFromRaw.id == contextID else {
                    throw MCPError.invalidParams("'tab' and 'context_id' target different compose tabs for '\(action)'.")
                }
                return tabFromRaw
            }

            guard let tab = tabs.first(where: { $0.id == contextID }) else {
                throw MCPError.invalidParams("Unknown compose tab context_id '\(contextID.uuidString)'.")
            }
            return tab
        }

        guard let rawTabParam, !rawTabParam.isEmpty else {
            let message = action == "close_tab"
                ? "Missing required 'tab' parameter (UUID or name) for 'close_tab' action."
                : "Missing required 'tab' or 'context_id' parameter for '\(action)' action."
            throw MCPError.invalidParams(message)
        }
        return try resolveComposeTab(rawTabParam: rawTabParam, tabs: tabs)
    }

    nonisolated func makeComposeTabSummary(
        tab: ComposeTabState,
        workspace: WorkspaceModel,
        windowID: Int,
        activeTabID: UUID?,
        boundTabID: UUID?
    ) -> MCPComposeTabSummary {
        let sel = tab.selection
        let sampleK = 3
        var allPaths = Set<String>()
        allPaths.reserveCapacity(
            sel.selectedPaths.count + sel.manualCodemapPaths.count + sel.slices.count
        )

        var samplePaths: [String] = []
        samplePaths.reserveCapacity(sampleK)

        @inline(__always)
        func considerForSample(_ path: String) {
            if samplePaths.count < sampleK {
                samplePaths.append(path)
                samplePaths.sort()
                return
            }
            guard let last = samplePaths.last, path < last else { return }
            let insertIndex = samplePaths.firstIndex(where: { path < $0 }) ?? samplePaths.count
            samplePaths.insert(path, at: insertIndex)
            samplePaths.removeLast()
        }

        for path in sel.selectedPaths where allPaths.insert(path).inserted {
            considerForSample(path)
        }
        for path in sel.manualCodemapPaths where allPaths.insert(path).inserted {
            considerForSample(path)
        }
        for path in sel.slices.keys where allPaths.insert(path).inserted {
            considerForSample(path)
        }

        let sampleNames = samplePaths.map { ($0 as NSString).lastPathComponent }
        return MCPComposeTabSummary(
            id: tab.id,
            contextID: tab.id,
            name: tab.name,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            windowID: windowID,
            isActive: activeTabID == tab.id,
            isBoundForClient: boundTabID == tab.id,
            totalFileCount: allPaths.count,
            sampleFileNames: sampleNames
        )
    }

    typealias BindContextRequest = RepoPromptShared.MCPBindContextRequest

    struct ResolvedBindTarget {
        let windowID: Int
        let workspaceID: UUID
        let workspaceName: String
        let tabID: UUID
        let tabName: String
        let repoPaths: [String]
        let matchedBy: String
        let createdTab: Bool
        let normalizedWorkingDirs: [String]?
    }

    enum BindTargetCurrentness {
        case exactContext
        case activeTab
    }

    typealias WorkingDirsBindResolution = RepoPromptShared.MCPWorkingDirsBindResolution

    typealias WorkingDirsWorkspaceMatchKind = RepoPromptShared.MCPWorkingDirsWorkspaceMatchKind

    private struct ActiveWorkspaceWindowSnapshot {
        let windowID: Int
        let isFocused: Bool
        let workspace: WorkspaceModel
    }

    struct WorkspaceMatch {
        let workspace: WorkspaceModel
        let showingWindowIDs: [Int]
        let kind: WorkingDirsWorkspaceMatchKind
        let normalizedRepoPaths: [String]
        let equivalentWorkspaceIDs: Set<UUID>
        let activeWorkspaceByWindowID: [Int: WorkspaceModel]

        init(
            workspace: WorkspaceModel,
            showingWindowIDs: [Int],
            kind: WorkingDirsWorkspaceMatchKind,
            normalizedRepoPaths: [String]? = nil,
            equivalentWorkspaceIDs: Set<UUID>? = nil,
            activeWorkspaceByWindowID: [Int: WorkspaceModel] = [:]
        ) {
            self.workspace = workspace
            self.showingWindowIDs = showingWindowIDs.sorted()
            self.kind = kind
            self.normalizedRepoPaths = normalizedRepoPaths ?? WorkspaceRootSetKey(paths: workspace.repoPaths).normalizedPaths
            self.equivalentWorkspaceIDs = equivalentWorkspaceIDs ?? [workspace.id]
            self.activeWorkspaceByWindowID = activeWorkspaceByWindowID
        }
    }

    private struct WorkingDirsMatchSelection {
        let match: WorkspaceMatch
        let disambiguatedByWindowID: Bool
    }

    private struct LogicalContextKey: Hashable {
        let workspaceID: UUID
        let tabID: UUID
    }

    nonisolated static let bindContextWindowSelectionMessage = "Multiple windows open. Supply 'window_id' or call 'bind_context' first."

    private nonisolated static func normalizeBindingPath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    private nonisolated static func parseWorkingDirs(_ value: Value?) throws -> [String] {
        guard let value else { return [] }
        let rawItems: [String]
        switch value {
        case let .array(values):
            rawItems = values.compactMap(\.stringValue)
        case let .string(raw):
            rawItems = raw
                .split(separator: ",", omittingEmptySubsequences: true)
                .map(String.init)
        default:
            throw MCPError.invalidParams("working_dirs must be an array of strings or a comma-separated string.")
        }

        var seen = Set<String>()
        var normalized: [String] = []
        for rawItem in rawItems {
            let normalizedPath = Self.normalizeBindingPath(rawItem)
            guard !normalizedPath.isEmpty else { continue }
            if seen.insert(normalizedPath).inserted {
                normalized.append(normalizedPath)
            }
        }
        return normalized
    }

    nonisolated static func parseBindContextRequest(_ args: [String: Value]) throws -> BindContextRequest {
        guard let rawOperation = args["op"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let op = BindContextRequest.Operation(rawValue: rawOperation)
        else {
            throw MCPError.invalidParams("bind_context requires op='list', 'status', or 'bind'.")
        }

        let contextID = try parseContextID(args["context_id"], action: "bind_context")
        let workingDirs = try parseWorkingDirs(args["working_dirs"])
        let windowID = args["window_id"]?.intValue
        let createIfMissing = args["create_if_missing"]?.boolValue ?? false
        let tabName = args["tab_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        if op == .bind {
            if contextID != nil, !workingDirs.isEmpty {
                throw MCPError.invalidParams("bind_context op='bind' accepts exactly one primary selector: context_id, working_dirs, or window_id.")
            }
            if createIfMissing, workingDirs.isEmpty {
                throw MCPError.invalidParams("create_if_missing is only valid when binding by working_dirs.")
            }
            if tabName != nil, workingDirs.isEmpty || !createIfMissing {
                throw MCPError.invalidParams("tab_name is only valid when bind_context creates a blank tab via working_dirs + create_if_missing=true.")
            }
            let selectorCount = (contextID != nil ? 1 : 0) + (!workingDirs.isEmpty ? 1 : 0) + ((windowID != nil && contextID == nil && workingDirs.isEmpty) ? 1 : 0)
            guard selectorCount == 1 else {
                throw MCPError.invalidParams("bind_context op='bind' requires exactly one primary selector: context_id, working_dirs, or window_id.")
            }
        }

        return BindContextRequest(
            op: op,
            contextID: contextID,
            workingDirs: workingDirs,
            windowID: windowID,
            createIfMissing: createIfMissing,
            tabName: tabName
        )
    }

    private static func bindingKindString(_ kind: MCPConnectionBindingSnapshot.BindingKind) -> String {
        switch kind {
        case .tabContext:
            "tab_context"
        case .unbound:
            "unbound"
        }
    }

    private static func unboundBindingSnapshot() -> MCPConnectionBindingSnapshot {
        MCPConnectionBindingSnapshot(
            windowID: nil,
            tabID: nil,
            workspaceID: nil,
            workspaceName: nil,
            tabName: nil,
            repoPaths: [],
            explicitlyBound: false,
            runID: nil
        )
    }

    private static func bindContextBindingSummary(from snapshot: MCPConnectionBindingSnapshot) -> MCPBindContextBindingSummary {
        MCPBindContextBindingSummary(
            bindingKind: bindingKindString(snapshot.bindingKind),
            windowID: snapshot.windowID,
            contextID: snapshot.tabID,
            workspaceID: snapshot.workspaceID,
            workspaceName: snapshot.workspaceName,
            tabName: snapshot.tabName,
            repoPaths: snapshot.repoPaths,
            explicit: snapshot.explicitlyBound,
            runScoped: snapshot.runID != nil
        )
    }

    static func bindContextWorkspaceDisplayName(_ workspace: WorkspaceModel?) -> String? {
        workspace?.name
    }

    private static func bindContextWorkspaceNote(windowID: Int, workspace: WorkspaceModel?) -> String? {
        guard workspace == nil else { return nil }
        return "Bound to window \(windowID) but no workspace is loaded. Use manage_workspaces action='switch' to load a workspace."
    }

    private func currentBindingSnapshot(for connectionID: UUID?) async -> MCPConnectionBindingSnapshot {
        guard let connectionID else {
            return Self.unboundBindingSnapshot()
        }

        let windows = windowStates.allWindows
        let snapshots = windows.map { ($0.windowID, $0.mcpServer.connectionBindingSnapshot(route: $0.mcpServer.routeResources, forConnection: connectionID)) }

        if let explicit = snapshots.first(where: { $0.1.bindingKind == .tabContext && $0.1.explicitlyBound && $0.1.runID == nil }) {
            return explicit.1
        }
        if let runScoped = snapshots.first(where: { $0.1.bindingKind == .tabContext && $0.1.runID != nil }) {
            return runScoped.1
        }
        if let context = snapshots.first(where: { $0.1.bindingKind == .tabContext }) {
            return context.1
        }

        if let selectedWindowID = await networkMgr.selectedWindow(for: connectionID),
           let selectedWindow = windows.first(where: { $0.windowID == selectedWindowID })
        {
            let workspace = selectedWindow.workspaceManager.activeWorkspace
            return MCPConnectionBindingSnapshot(
                windowID: selectedWindowID,
                tabID: nil,
                workspaceID: workspace?.id,
                workspaceName: Self.bindContextWorkspaceDisplayName(workspace),
                tabName: nil,
                repoPaths: workspace.map { WorkspaceManagerViewModel.loadableRepoPaths(for: $0) } ?? [],
                explicitlyBound: false,
                runID: nil
            )
        }

        return Self.unboundBindingSnapshot()
    }

    func currentBindingSummary(for connectionID: UUID?) async -> MCPBindContextBindingSummary {
        await Self.bindContextBindingSummary(from: currentBindingSnapshot(for: connectionID))
    }

    func bindContextWindowNote(windowID: Int?) -> String? {
        guard let windowID,
              let window = windowStates.allWindows.first(where: { $0.windowID == windowID }) else { return nil }
        return Self.bindContextWorkspaceNote(windowID: windowID, workspace: window.workspaceManager.activeWorkspace)
    }

    private nonisolated static func workspaceMatches(
        forNormalizedWorkingDirs normalizedWorkingDirs: [String],
        workspaces: [WorkspaceModel],
        kind: WorkingDirsWorkspaceMatchKind,
        includeHidden: Bool
    ) -> [WorkspaceModel] {
        switch kind {
        case .exact:
            WorkspaceManagerViewModel.exactWorkspaceMatches(
                forNormalizedWorkingDirs: normalizedWorkingDirs,
                workspaces: workspaces,
                includeHidden: includeHidden
            )
        case .superset:
            WorkspaceManagerViewModel.supersetWorkspaceMatches(
                forNormalizedWorkingDirs: normalizedWorkingDirs,
                workspaces: workspaces,
                includeHidden: includeHidden
            )
        }
    }

    private static func activeWorkspaceSnapshots(from windows: [WindowState]) -> [ActiveWorkspaceWindowSnapshot] {
        windows.compactMap { window in
            guard let workspace = window.workspaceManager.activeWorkspace else { return nil }
            return ActiveWorkspaceWindowSnapshot(
                windowID: window.windowID,
                isFocused: window.isCurrentlyFocused,
                workspace: workspace
            )
        }
    }

    private nonisolated static func workspaceSort(_ lhs: WorkspaceModel, _ rhs: WorkspaceModel) -> Bool {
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

    private nonisolated static func preferredWorkspaceByRecencyAndName(_ lhs: WorkspaceModel, _ rhs: WorkspaceModel) -> Bool {
        if lhs.isHiddenInMenus != rhs.isHiddenInMenus {
            return !lhs.isHiddenInMenus
        }
        if lhs.lastUsed != rhs.lastUsed {
            return lhs.lastUsed > rhs.lastUsed
        }
        if lhs.dateModified != rhs.dateModified {
            return lhs.dateModified > rhs.dateModified
        }
        return workspaceSort(lhs, rhs)
    }

    private nonisolated static func canonicalWorkspace(
        for rootSetKey: WorkspaceRootSetKey,
        candidates: [WorkspaceModel],
        activeWindowSnapshots: [ActiveWorkspaceWindowSnapshot]
    ) -> WorkspaceModel? {
        let activeEquivalentSnapshots = activeWindowSnapshots
            .filter {
                !$0.workspace.isSystemWorkspace
                    && !$0.workspace.isEphemeral
                    && WorkspaceRootSetKey(paths: $0.workspace.repoPaths) == rootSetKey
            }
        if let focused = activeEquivalentSnapshots
            .filter(\.isFocused)
            .sorted(by: { $0.windowID < $1.windowID })
            .first
        {
            return focused.workspace
        }
        if let active = activeEquivalentSnapshots
            .sorted(by: { $0.windowID < $1.windowID })
            .first
        {
            return active.workspace
        }
        return candidates.sorted(by: preferredWorkspaceByRecencyAndName).first
    }

    private nonisolated static func collapsedWorkspaceMatches(
        normalizedWorkingDirs: [String],
        kind: WorkingDirsWorkspaceMatchKind,
        diskWorkspaces: [WorkspaceModel],
        activeWindowSnapshots: [ActiveWorkspaceWindowSnapshot],
        includeActiveWindowWorkspaces: Bool,
        includeHidden: Bool
    ) -> [WorkspaceMatch] {
        var groupedCandidates: [WorkspaceRootSetKey: [UUID: WorkspaceModel]] = [:]
        for workspace in workspaceMatches(forNormalizedWorkingDirs: normalizedWorkingDirs, workspaces: diskWorkspaces, kind: kind, includeHidden: includeHidden) {
            let key = WorkspaceRootSetKey(paths: workspace.repoPaths)
            guard !key.isEmpty else { continue }
            groupedCandidates[key, default: [:]][workspace.id] = workspace
        }

        let reusableActiveSnapshots = activeWindowSnapshots.filter { snapshot in
            !snapshot.workspace.isSystemWorkspace
                && !snapshot.workspace.isEphemeral
                && (includeHidden || !snapshot.workspace.isHiddenInMenus)
        }

        if includeActiveWindowWorkspaces {
            for snapshot in reusableActiveSnapshots {
                let activeWorkspace = snapshot.workspace
                guard workspaceMatches(forNormalizedWorkingDirs: normalizedWorkingDirs, workspaces: [activeWorkspace], kind: kind, includeHidden: includeHidden).contains(where: { $0.id == activeWorkspace.id }) else {
                    continue
                }
                let key = WorkspaceRootSetKey(paths: activeWorkspace.repoPaths)
                guard !key.isEmpty else { continue }
                groupedCandidates[key, default: [:]][activeWorkspace.id] = activeWorkspace
            }
        }

        return groupedCandidates.compactMap { key, candidatesByID -> WorkspaceMatch? in
            let candidates = Array(candidatesByID.values)
            guard !candidates.isEmpty,
                  let representative = canonicalWorkspace(
                      for: key,
                      candidates: candidates,
                      activeWindowSnapshots: reusableActiveSnapshots
                  ) else { return nil }
            let activeWorkspaceByWindowID = Dictionary(uniqueKeysWithValues: reusableActiveSnapshots.compactMap { snapshot -> (Int, WorkspaceModel)? in
                guard WorkspaceRootSetKey(paths: snapshot.workspace.repoPaths) == key else { return nil }
                return (snapshot.windowID, snapshot.workspace)
            })
            let equivalentWorkspaceIDs = Set(candidates.map(\.id)).union(activeWorkspaceByWindowID.values.map(\.id))
            return WorkspaceMatch(
                workspace: representative,
                showingWindowIDs: Array(activeWorkspaceByWindowID.keys).sorted(),
                kind: kind,
                normalizedRepoPaths: key.normalizedPaths,
                equivalentWorkspaceIDs: equivalentWorkspaceIDs,
                activeWorkspaceByWindowID: activeWorkspaceByWindowID
            )
        }.sorted { lhs, rhs in
            workspaceSort(lhs.workspace, rhs.workspace)
        }
    }

    private func workspaceMatchesFromDisk(
        normalizedWorkingDirs: [String],
        kind: WorkingDirsWorkspaceMatchKind
    ) async throws -> [WorkspaceMatch] {
        let windows = windowStates.allWindows
        guard let inventoryWindow = windows.first else {
            throw MCPError.invalidParams("No windows available to load workspace list. Open at least one window first.")
        }
        let activeWindowSnapshots = Self.activeWorkspaceSnapshots(from: windows)
        let diskWorkspaces = await loadWorkspaceInventorySnapshot(
            from: inventoryWindow.workspaceManager,
            includeHidden: false
        )
        return Self.collapsedWorkspaceMatches(
            normalizedWorkingDirs: normalizedWorkingDirs,
            kind: kind,
            diskWorkspaces: diskWorkspaces,
            activeWindowSnapshots: activeWindowSnapshots,
            includeActiveWindowWorkspaces: false,
            includeHidden: false
        )
    }

    private func workspaceMatchesIncludingActiveWindows(
        normalizedWorkingDirs: [String],
        kind: WorkingDirsWorkspaceMatchKind
    ) async throws -> [WorkspaceMatch] {
        let windows = windowStates.allWindows
        guard let inventoryWindow = windows.first else {
            throw MCPError.invalidParams("No windows available to load workspace list. Open at least one window first.")
        }
        let activeWindowSnapshots = Self.activeWorkspaceSnapshots(from: windows)
        let diskWorkspaces = await loadWorkspaceInventorySnapshot(
            from: inventoryWindow.workspaceManager,
            includeHidden: false
        )
        return Self.collapsedWorkspaceMatches(
            normalizedWorkingDirs: normalizedWorkingDirs,
            kind: kind,
            diskWorkspaces: diskWorkspaces,
            activeWindowSnapshots: activeWindowSnapshots,
            includeActiveWindowWorkspaces: true,
            includeHidden: false
        )
    }

    private func exactWorkspaceMatchesIncludingActiveWindows(
        normalizedWorkingDirs: [String]
    ) async throws -> [WorkspaceMatch] {
        try await workspaceMatchesIncludingActiveWindows(normalizedWorkingDirs: normalizedWorkingDirs, kind: .exact)
    }

    private func supersetWorkspaceMatchesIncludingActiveWindows(
        normalizedWorkingDirs: [String]
    ) async throws -> [WorkspaceMatch] {
        try await workspaceMatchesIncludingActiveWindows(normalizedWorkingDirs: normalizedWorkingDirs, kind: .superset)
    }

    private nonisolated static func workspaceMatch(
        inRequestedWindow windowID: Int,
        matches: [WorkspaceMatch]
    ) -> WorkspaceMatch? {
        matches.filter { $0.showingWindowIDs.contains(windowID) }.only
    }

    private nonisolated static func selectedWorkingDirsMatch(
        in matches: [WorkspaceMatch],
        requestedWindowID windowID: Int?
    ) -> WorkingDirsMatchSelection? {
        if let windowID,
           let windowDisambiguatedMatch = workspaceMatch(inRequestedWindow: windowID, matches: matches)
        {
            return WorkingDirsMatchSelection(match: windowDisambiguatedMatch, disambiguatedByWindowID: matches.count > 1)
        }
        if let onlyMatch = matches.only {
            return WorkingDirsMatchSelection(match: onlyMatch, disambiguatedByWindowID: false)
        }
        return nil
    }

    private nonisolated static func workingDirsMatchCandidates(
        exactMatches: [WorkspaceMatch],
        supersetMatches: [WorkspaceMatch]
    ) -> [WorkspaceMatch] {
        exactMatches.isEmpty ? supersetMatches : exactMatches
    }

    nonisolated static func test_exactWorkspaceMatchForWindowID(
        _ windowID: Int,
        matches: [(workspace: WorkspaceModel, showingWindowIDs: [Int])]
    ) -> WorkspaceModel? {
        workspaceMatch(
            inRequestedWindow: windowID,
            matches: matches.map { match in
                WorkspaceMatch(workspace: match.workspace, showingWindowIDs: match.showingWindowIDs, kind: .exact)
            }
        )?.workspace
    }

    nonisolated static func test_selectedWorkingDirsWorkspaceMatch(
        windowID: Int?,
        exactMatches: [(workspace: WorkspaceModel, showingWindowIDs: [Int])],
        supersetMatches: [(workspace: WorkspaceModel, showingWindowIDs: [Int])]
    ) -> (workspace: WorkspaceModel, kind: String, matchedBy: String)? {
        let matches = workingDirsMatchCandidates(
            exactMatches: exactMatches.map { match in
                WorkspaceMatch(workspace: match.workspace, showingWindowIDs: match.showingWindowIDs, kind: .exact)
            },
            supersetMatches: supersetMatches.map { match in
                WorkspaceMatch(workspace: match.workspace, showingWindowIDs: match.showingWindowIDs, kind: .superset)
            }
        )
        guard let selection = selectedWorkingDirsMatch(in: matches, requestedWindowID: windowID) else { return nil }
        let kindDescription = switch selection.match.kind {
        case .exact:
            "exact"
        case .superset:
            "superset"
        }
        let matchedBy = workingDirsMatchedBy(
            matchKind: selection.match.kind,
            candidateCount: matches.count,
            disambiguatedByWindowID: selection.disambiguatedByWindowID
        )
        return (selection.match.workspace, kindDescription, matchedBy)
    }

    nonisolated static func test_collapsedWorkingDirsWorkspaceMatches(
        workingDirs: [String],
        diskWorkspaces: [WorkspaceModel],
        activeWindows: [(windowID: Int, workspace: WorkspaceModel, isFocused: Bool)],
        kind: String = "exact",
        includeActiveWindowWorkspaces: Bool = true,
        includeHidden: Bool = false
    ) -> [(workspace: WorkspaceModel, showingWindowIDs: [Int], equivalentWorkspaceIDs: [UUID], activeWorkspaceIDsByWindowID: [Int: UUID], normalizedRepoPaths: [String])] {
        let matchKind: WorkingDirsWorkspaceMatchKind = kind == "superset" ? .superset : .exact
        let normalizedWorkingDirs = WorkspaceManagerViewModel.normalizedExactWorkspaceDirectorySet(workingDirs)
        let snapshots = activeWindows.map { activeWindow in
            ActiveWorkspaceWindowSnapshot(
                windowID: activeWindow.windowID,
                isFocused: activeWindow.isFocused,
                workspace: activeWindow.workspace
            )
        }
        return collapsedWorkspaceMatches(
            normalizedWorkingDirs: normalizedWorkingDirs,
            kind: matchKind,
            diskWorkspaces: diskWorkspaces,
            activeWindowSnapshots: snapshots,
            includeActiveWindowWorkspaces: includeActiveWindowWorkspaces,
            includeHidden: includeHidden
        ).map { match in
            (
                workspace: match.workspace,
                showingWindowIDs: match.showingWindowIDs,
                equivalentWorkspaceIDs: match.equivalentWorkspaceIDs.sorted { $0.uuidString < $1.uuidString },
                activeWorkspaceIDsByWindowID: match.activeWorkspaceByWindowID.mapValues(\.id),
                normalizedRepoPaths: match.normalizedRepoPaths
            )
        }
    }

    nonisolated static func preferredOpenWindowID(
        showingWindowIDs: [Int],
        selectedWindowID: Int?,
        focusedWindowID: Int?
    ) -> Int? {
        if let selectedWindowID, showingWindowIDs.contains(selectedWindowID) {
            return selectedWindowID
        }
        if let focusedWindowID, showingWindowIDs.contains(focusedWindowID) {
            return focusedWindowID
        }
        return showingWindowIDs.sorted().first
    }

    nonisolated static func test_preferredOpenWindowID(
        showingWindowIDs: [Int],
        selectedWindowID: Int?,
        focusedWindowID: Int?
    ) -> Int? {
        preferredOpenWindowID(
            showingWindowIDs: showingWindowIDs,
            selectedWindowID: selectedWindowID,
            focusedWindowID: focusedWindowID
        )
    }

    func openRoutingWindow() async throws -> WindowState {
        do {
            return try await windowStates.openNewMainWindow()
        } catch let error as WindowOpenError {
            throw MCPError.internalError("Failed to open new window: \(error.localizedDescription)")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MCPError.internalError("Failed to open new window: \(error)")
        }
    }

    private func openInitializedWindow() async throws -> WindowState {
        let newWindow = try await openRoutingWindow()
        await newWindow.workspaceManager.awaitInitialized()
        return newWindow
    }

    private func openNewWindowShowingWorkspace(
        _ workspace: WorkspaceModel,
        agentOpen: AgentWorkspaceOpen? = nil,
        admitCorrelatedDispatch: (@MainActor () -> Bool)? = nil
    ) async throws -> WindowState {
        let newWindow: WindowState = if let agentOpen {
            try await windowStates.openNewMainWindow(requestID: agentOpen.requestID, admitDispatch: admitCorrelatedDispatch)
        } else {
            try await openRoutingWindow()
        }
        agentOpen?.windowID = newWindow.windowID
        agentOpen?.window = newWindow
        await newWindow.awaitWorkspaceRoutingReadiness()
        try Task.checkCancellation()
        if agentOpen != nil {
            while !newWindow.workspaceManager.isInitialized || newWindow.workspaceManager.isSwitchingWorkspace || newWindow.nsWindow == nil {
                guard !newWindow.isClosing else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(50))
            }
            try Task.checkCancellation()
            if let existing = readyAgentWorkspaceWindow(workspace.id, excluding: newWindow.windowID) {
                let eligible = await existing.workspaceManager.agentOpenDestinationIsEligible(workspace, agentFolder: agentOpen?.agentFolder)
                try Task.checkCancellation()
                guard eligible else { throw MCPError.invalidRequest("Saved workspace is unavailable.") }
                if readyAgentWorkspaceWindow(workspace.id, excluding: newWindow.windowID) === existing {
                    agentOpen?.reusedWindow = true
                    return existing
                }
            }
        }
        let switchResult = await newWindow.workspaceManager.requestWorkspaceSwitch(
            to: workspace, saveState: true, silent: agentOpen != nil,
            requiresEligibleAgentDestination: agentOpen != nil, agentFolder: agentOpen?.agentFolder
        )
        if agentOpen != nil {
            guard switchResult.didSwitch, !newWindow.isClosing, newWindow.nsWindow != nil,
                  newWindow.workspaceManager.activeWorkspaceID == workspace.id
            else {
                throw MCPError.invalidRequest("Workspace switch was not confirmed.")
            }
        } else if !switchResult.didSwitch {
            throw MCPError.invalidRequest(switchResult.message ?? "Workspace switch was cancelled.")
        }
        return newWindow
    }

    func waitForAgentWorkspaceRestore(id: UUID) async {
        // Use the same window registry that chooses and creates the destination.
        _ = await windowStates.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id)
    }

    func savedWorkspaceForAgentOpen(id: UUID, source: WindowState?, client: DomainWorkspaceAuthorityClient?) async -> WorkspaceModel? {
        if let client {
            return await WorkspaceManagerViewModel.savedAgentOpenDestination(id: id, client: client, presenter: source?.workspaceManager)
        }
        guard let source else { return nil }
        let matches = await loadWorkspaceInventorySnapshot(from: source.workspaceManager, includeHidden: true)
            .filter { $0.id == id }
        guard let workspace = matches.only,
              WorkspaceManagerViewModel.qualifiesAsAgentOpenDestination(workspace) else { return nil }
        return workspace
    }

    func ensureAgentWorkspaceWindow(
        _ workspace: WorkspaceModel,
        sourceWindowID: Int?,
        agentFolder: DomainWorkspaceAuthorityClient.AgentFolder? = nil,
        canDispatch: @escaping @MainActor () -> Bool,
        claimDispatch: @escaping @MainActor (@Sendable () -> Bool) -> Bool
    ) async throws -> AgentWorkspaceOpenResult {
        try Task.checkCancellation()
        guard canDispatch() else { return .ineligible }
        if let window = readyAgentWorkspaceWindow(workspace.id, preferred: sourceWindowID) {
            let eligible = await window.workspaceManager.agentOpenDestinationIsEligible(workspace, agentFolder: agentFolder)
            try Task.checkCancellation()
            guard canDispatch() else { return .ineligible }
            guard eligible else { return .failed }
            if readyAgentWorkspaceWindow(workspace.id, preferred: sourceWindowID) === window {
                return .alreadyOpen(window.windowID)
            }
        }

        let cancelledBeforeDispatch = OSAllocatedUnfairLock(initialState: false)
        let pending: AgentWorkspaceOpen
        let joins: Bool
        if let existing = agentWorkspaceOpens[workspace.id] {
            guard existing.destination == workspace.agentOpenDestination, existing.agentFolder == agentFolder else { return .failed }
            pending = existing
            joins = true
        } else {
            pending = AgentWorkspaceOpen(destination: workspace.agentOpenDestination, agentFolder: agentFolder)
            joins = false
            agentWorkspaceOpens[workspace.id] = pending
            // The SwiftUI open request cannot be retracted; keep tracking it even if all callers leave.
            let opening = Task { @MainActor in
                defer {
                    pending.settlementWatchdog?.cancel()
                    pending.settlementWatchdog = nil
                    if agentWorkspaceOpens[workspace.id] === pending {
                        agentWorkspaceOpens.removeValue(forKey: workspace.id)
                    }
                }
                guard !windowStates.isTerminating else {
                    pending.result = .failed
                    return
                }
                var refusedBeforeDispatch = false
                do {
                    let window = try await openNewWindowShowingWorkspace(workspace, agentOpen: pending) {
                        // Cancellation and dispatch compete at the final point before SwiftUI sees the request.
                        let accepted = canDispatch() && claimDispatch {
                            cancelledBeforeDispatch.withLock { decided in
                                guard !decided else { return false }
                                decided = true
                                return true
                            }
                        }
                        refusedBeforeDispatch = !accepted
                        return accepted
                    }
                    pending.result = pending.reusedWindow ? .alreadyOpen(window.windowID) : .opened(window.windowID)
                } catch is CancellationError {
                    pending.result = refusedBeforeDispatch ? .ineligible : .unconfirmed(pending.windowID)
                } catch WindowOpenError.openerUnavailable {
                    pending.result = .failed
                } catch {
                    pending.result = .unconfirmed(pending.windowID)
                }
            }
            pending.settlementWatchdog = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                opening.cancel()
                pending.result = .unconfirmed(pending.windowID)
                // A cancelled worker cannot publish a switch that has not passed its commit gate.
                // Keep the reservation if activation already owns that gate; don't open over it.
                if pending.window?.workspaceManager.hasCommittedRequestedWorkspaceSwitch != true,
                   agentWorkspaceOpens[workspace.id] === pending
                {
                    agentWorkspaceOpens.removeValue(forKey: workspace.id)
                }
            }
        }
        let result = try await withTaskCancellationHandler {
            try await pending.waitForConfirmation()
        } onCancel: {
            if !joins { cancelledBeforeDispatch.withLock { $0 = true } }
        }
        let confirmed = try await result.confirmingDestination(joining: joins, destinationIsCurrent: { id in
            guard let window = windowStates.window(withID: id) else { return false }
            return await window.workspaceManager.agentOpenDestinationIsEligible(workspace, agentFolder: agentFolder)
        }, canDispatch: canDispatch, readyWindowID: { id in
            readyAgentWorkspaceWindow(workspace.id, preferred: id)?.windowID
        })
        if joins, result == .ineligible, confirmed == .ineligible, canDispatch() {
            // The first caller lost authority before creating any window. Use this caller's fence.
            return try await ensureAgentWorkspaceWindow(
                workspace, sourceWindowID: sourceWindowID, agentFolder: agentFolder, canDispatch: canDispatch, claimDispatch: claimDispatch
            )
        }
        return confirmed
    }

    private func isPendingAgentWindow(_ window: WindowState) -> Bool {
        guard let requestID = window.mcpOpenRequestID else { return false }
        return agentWorkspaceOpens.values.contains { $0.requestID == requestID }
    }

    private func readyAgentWorkspaceWindow(_ id: UUID, preferred: Int? = nil, excluding: Int? = nil) -> WindowState? {
        let matches = windowStates.allWindows.filter {
            $0.windowID != excluding && !$0.isClosing && $0.nsWindow != nil
                && !$0.workspaceManager.isSwitchingWorkspace && $0.workspaceManager.activeWorkspaceID == id
                && !isPendingAgentWindow($0)
        }
        return matches.first { $0.windowID == preferred } ?? matches.min { $0.windowID < $1.windowID }
    }

    private func resolveWorkspaceApprovalWindow(
        requestedWindowID: Int?,
        openInNewWindow: Bool
    ) async throws -> WindowState {
        let windows = windowStates.allWindows
        let focusedWindowID = windows.first(where: { $0.isCurrentlyFocused })?.windowID
        let approvalWindow: WindowState? = {
            if let requestedWindowID {
                return windows.first(where: { $0.windowID == requestedWindowID })
            }
            if openInNewWindow {
                if let focusedWindowID {
                    return windows.first(where: { $0.windowID == focusedWindowID })
                }
                return windows.last ?? windows.first
            }
            return windows.only
        }()
        if let requestedWindowID, approvalWindow == nil {
            let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
            throw MCPError.invalidParams("Unknown window_id \(requestedWindowID). Valid window IDs: \(validIDs)")
        }
        if !openInNewWindow, requestedWindowID == nil, windows.count != 1 {
            throw MCPError.invalidParams(Self.bindContextWindowSelectionMessage)
        }
        guard let approvalWindow else {
            throw MCPError.invalidParams("No windows available to create workspace. Open at least one window first.")
        }
        return approvalWindow
    }

    private func createWorkspace(
        in window: WindowState,
        name: String,
        repoPaths: [String],
        switchToCreated: Bool
    ) async throws -> WorkspaceModel {
        let newWorkspace = window.workspaceManager.createWorkspace(name: name, repoPaths: repoPaths, savedInLibrary: false)
        if switchToCreated {
            let switchResult = await window.workspaceManager.requestWorkspaceSwitch(to: newWorkspace, saveState: true)
            if !switchResult.didSwitch {
                throw MCPError.invalidRequest(switchResult.message ?? "Workspace switch was cancelled.")
            }
        }
        return newWorkspace
    }

    private func derivedWorkspaceName(
        normalizedWorkingDirs: [String],
        creationNameHint: String?,
        existingWorkspaces: [WorkspaceModel]
    ) -> String {
        let trimmedHint = creationNameHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let derivedBaseName = normalizedWorkingDirs
            .map { URL(fileURLWithPath: $0).lastPathComponent }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: ", ")
        let baseName = trimmedHint.isEmpty ? derivedBaseName : trimmedHint
        let resolvedBaseName = baseName.isEmpty ? "Workspace" : baseName
        if !existingWorkspaces.contains(where: { $0.name == resolvedBaseName }) {
            return resolvedBaseName
        }
        var counter = 1
        var candidate = "\(resolvedBaseName) (\(counter))"
        while existingWorkspaces.contains(where: { $0.name == candidate }) {
            counter += 1
            candidate = "\(resolvedBaseName) (\(counter))"
        }
        return candidate
    }

    private func describeWorkspaceMatches(_ matches: [WorkspaceMatch]) -> String {
        matches.map { match in
            let windows = match.showingWindowIDs.isEmpty ? "none" : match.showingWindowIDs.map(String.init).joined(separator: ", ")
            return "workspace=\(match.workspace.name) (\(match.workspace.id.uuidString)) • windows=[\(windows)]"
        }.joined(separator: "\n- ")
    }

    private func workingDirsAmbiguityMessage(
        normalizedWorkingDirs: [String],
        matches: [WorkspaceMatch],
        windowID: Int?,
        afterApproval: Bool = false
    ) -> String {
        let phaseSuffix = afterApproval ? " after approval" : ""
        let kind = matches.first?.kind ?? .exact
        let guidance = switch (kind, windowID) {
        case let (.superset, windowID?):
            "window_id=\(windowID) did not disambiguate because that window is not showing exactly one of the superset matching workspaces. Supply window_id for a window showing the intended workspace, bind by context_id, or pass the full workspace repo_paths set to get an exact match."
        case (.superset, nil):
            "Supply window_id for a window showing the intended workspace, bind by context_id, or pass the full workspace repo_paths set to get an exact match."
        case let (.exact, windowID?):
            "window_id=\(windowID) did not disambiguate because that window is not showing exactly one of the \(kind.ambiguityGuidanceSubject). Delete the duplicate workspace with manage_workspaces action='delete'."
        case (.exact, nil):
            "Supply window_id to disambiguate, or delete the duplicate workspace with manage_workspaces action='delete'."
        }
        return "working_dirs [\(normalizedWorkingDirs.joined(separator: ", "))] \(kind.ambiguityDescription) multiple workspaces\(phaseSuffix):\n- \(describeWorkspaceMatches(matches))\n\(guidance)"
    }

    private nonisolated static func workingDirsMatchedBy(
        matchKind: WorkingDirsWorkspaceMatchKind,
        candidateCount: Int,
        disambiguatedByWindowID: Bool
    ) -> String {
        let baseDescription = matchKind.matchedByDescription
        guard disambiguatedByWindowID else { return baseDescription }
        let disambiguationDescription = "disambiguated by window_id from \(candidateCount) candidates"
        switch matchKind {
        case .exact:
            return "working_dirs (\(disambiguationDescription))"
        case .superset:
            return "working_dirs (matched by workspace repo_paths superset; \(disambiguationDescription))"
        }
    }

    nonisolated static func test_workingDirsMatchedBy(candidateCount: Int, disambiguatedByWindowID: Bool) -> String {
        workingDirsMatchedBy(matchKind: .exact, candidateCount: candidateCount, disambiguatedByWindowID: disambiguatedByWindowID)
    }

    nonisolated static func test_supersetWorkingDirsMatchedBy(candidateCount: Int, disambiguatedByWindowID: Bool) -> String {
        workingDirsMatchedBy(matchKind: .superset, candidateCount: candidateCount, disambiguatedByWindowID: disambiguatedByWindowID)
    }

    private func workingDirsResolution(
        windowID: Int,
        workspace: WorkspaceModel,
        normalizedWorkingDirs: [String],
        matchedBy: String,
        createdWorkspace: Bool
    ) -> WorkingDirsBindResolution {
        WorkingDirsBindResolution(
            windowID: windowID,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            repoPaths: workspace.repoPaths,
            matchedBy: matchedBy,
            createdWorkspace: createdWorkspace,
            normalizedWorkingDirs: normalizedWorkingDirs
        )
    }

    private func resolveMatchToWindow(
        _ match: WorkspaceMatch,
        connectionID: UUID?,
        normalizedWorkingDirs: [String],
        matchedBy: String,
        createdWorkspace: Bool
    ) async throws -> WorkingDirsBindResolution {
        let selectedWindowID: Int? = if let connectionID {
            await networkMgr.selectedWindow(for: connectionID)
        } else {
            nil
        }
        let focusedWindowID = windowStates.allWindows.first(where: { $0.isCurrentlyFocused })?.windowID
        if let preferredWindowID = Self.preferredOpenWindowID(
            showingWindowIDs: match.showingWindowIDs,
            selectedWindowID: selectedWindowID,
            focusedWindowID: focusedWindowID
        ) {
            if let activeEquivalentWorkspace = match.activeWorkspaceByWindowID[preferredWindowID] {
                return workingDirsResolution(
                    windowID: preferredWindowID,
                    workspace: activeEquivalentWorkspace,
                    normalizedWorkingDirs: normalizedWorkingDirs,
                    matchedBy: matchedBy,
                    createdWorkspace: createdWorkspace
                )
            }

            if let targetWindow = windowStates.allWindows.first(where: { $0.windowID == preferredWindowID }) {
                await targetWindow.awaitWorkspaceRoutingReadiness(for: match.workspace.id)
                try Task.checkCancellation()
                if targetWindow.workspaceManager.activeWorkspace?.id != match.workspace.id {
                    let switchResult = await targetWindow.workspaceManager.requestWorkspaceSwitch(to: match.workspace, saveState: true)
                    if !switchResult.didSwitch {
                        throw MCPError.invalidRequest(switchResult.message ?? "Workspace switch was cancelled.")
                    }
                }
                return workingDirsResolution(
                    windowID: targetWindow.windowID,
                    workspace: match.workspace,
                    normalizedWorkingDirs: normalizedWorkingDirs,
                    matchedBy: matchedBy,
                    createdWorkspace: createdWorkspace
                )
            }
        }

        let newWindow = try await openNewWindowShowingWorkspace(match.workspace)
        return workingDirsResolution(
            windowID: newWindow.windowID,
            workspace: match.workspace,
            normalizedWorkingDirs: normalizedWorkingDirs,
            matchedBy: matchedBy,
            createdWorkspace: createdWorkspace
        )
    }

    private func resolveExistingWorkingDirsMatch(
        _ match: WorkspaceMatch,
        requestedWindowID: Int?,
        connectionID: UUID?,
        normalizedWorkingDirs: [String],
        matchedBy: String,
        createdWorkspace: Bool
    ) async throws -> WorkingDirsBindResolution {
        if let requestedWindowID {
            let windows = windowStates.allWindows
            guard let requestedWindow = windows.first(where: { $0.windowID == requestedWindowID }) else {
                let validIDs = windows.map(\.windowID).sorted().map(String.init).joined(separator: ", ")
                throw MCPError.invalidParams("Requested window_id \(requestedWindowID) is no longer available. Valid window IDs: \(validIDs)")
            }
            if let activeEquivalentWorkspace = match.activeWorkspaceByWindowID[requestedWindowID] {
                return workingDirsResolution(
                    windowID: requestedWindow.windowID,
                    workspace: activeEquivalentWorkspace,
                    normalizedWorkingDirs: normalizedWorkingDirs,
                    matchedBy: matchedBy,
                    createdWorkspace: createdWorkspace
                )
            }
            await requestedWindow.awaitWorkspaceRoutingReadiness(for: match.workspace.id)
            try Task.checkCancellation()
            if requestedWindow.workspaceManager.activeWorkspace?.id != match.workspace.id {
                let switchResult = await requestedWindow.workspaceManager.requestWorkspaceSwitch(to: match.workspace, saveState: true)
                if !switchResult.didSwitch {
                    throw MCPError.invalidRequest(switchResult.message ?? "Workspace switch was cancelled.")
                }
            }
            return workingDirsResolution(
                windowID: requestedWindow.windowID,
                workspace: match.workspace,
                normalizedWorkingDirs: normalizedWorkingDirs,
                matchedBy: matchedBy,
                createdWorkspace: createdWorkspace
            )
        }

        return try await resolveMatchToWindow(
            match,
            connectionID: connectionID,
            normalizedWorkingDirs: normalizedWorkingDirs,
            matchedBy: matchedBy,
            createdWorkspace: createdWorkspace
        )
    }

    private func ensureResolvedWorkspaceIsLoaded(_ resolution: WorkingDirsBindResolution) throws {
        guard let targetWindow = windowStates.allWindows.first(where: { $0.windowID == resolution.windowID }),
              let activeWorkspace = targetWindow.workspaceManager.activeWorkspace,
              activeWorkspace.id == resolution.workspaceID
        else {
            throw MCPError.invalidRequest(
                "Workspace '\(resolution.workspaceName)' was matched but is not loaded in window \(resolution.windowID). Use manage_workspaces action='switch' workspace='\(resolution.workspaceName)' window_id=\(resolution.windowID) to load it."
            )
        }
    }

    private func resolveExistingWorkingDirsBindResolution(
        normalizedWorkingDirs: [String],
        windowID: Int?,
        connectionID: UUID?,
        afterApproval: Bool
    ) async throws -> WorkingDirsBindResolution? {
        let exactMatches = try await exactWorkspaceMatchesIncludingActiveWindows(normalizedWorkingDirs: normalizedWorkingDirs)
        let supersetMatches = exactMatches.isEmpty
            ? try await supersetWorkspaceMatchesIncludingActiveWindows(normalizedWorkingDirs: normalizedWorkingDirs)
            : []
        let matches = Self.workingDirsMatchCandidates(exactMatches: exactMatches, supersetMatches: supersetMatches)
        let matchSelection = Self.selectedWorkingDirsMatch(in: matches, requestedWindowID: windowID)
        if matches.count > 1,
           matchSelection == nil
        {
            throw MCPError.invalidParams(
                workingDirsAmbiguityMessage(
                    normalizedWorkingDirs: normalizedWorkingDirs,
                    matches: matches,
                    windowID: windowID,
                    afterApproval: afterApproval
                )
            )
        }

        guard let matchSelection else { return nil }
        let match = matchSelection.match
        let matchedBy = Self.workingDirsMatchedBy(
            matchKind: match.kind,
            candidateCount: matches.count,
            disambiguatedByWindowID: matchSelection.disambiguatedByWindowID
        )
        let resolution = try await resolveExistingWorkingDirsMatch(
            match,
            requestedWindowID: windowID,
            connectionID: connectionID,
            normalizedWorkingDirs: normalizedWorkingDirs,
            matchedBy: matchedBy,
            createdWorkspace: false
        )
        try ensureResolvedWorkspaceIsLoaded(resolution)
        return resolution
    }

    private func createBlankBindTarget(
        in window: WindowState,
        tabName: String?,
        matchedBy: String,
        normalizedWorkingDirs: [String]? = nil
    ) async throws -> ResolvedBindTarget {
        guard let workspace = window.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace in target window. Use manage_workspaces action='list' to see available workspaces, then action='switch' to load one.")
        }
        guard let createdTab = await window.promptManager.createBackgroundComposeTab(strategy: .blank, name: tabName) else {
            throw MCPError.internalError("Failed to create a blank compose tab in window \(window.windowID).")
        }
        return ResolvedBindTarget(
            windowID: window.windowID,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            tabID: createdTab.id,
            tabName: createdTab.name,
            repoPaths: workspace.repoPaths,
            matchedBy: matchedBy,
            createdTab: true,
            normalizedWorkingDirs: normalizedWorkingDirs
        )
    }

    func resolveWindowForBinding(windowID: Int?) throws -> WindowState {
        let windows = windowStates.allWindows
        let targetWindow: WindowState? = {
            if let windowID {
                return windows.first(where: { $0.windowID == windowID })
            }
            return windows.only
        }()

        if let windowID, targetWindow == nil {
            let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
            throw MCPError.invalidParams("Unknown window_id \(windowID). Valid window IDs: \(validIDs)")
        }
        if windowID == nil, windows.count != 1 {
            throw MCPError.invalidParams(Self.bindContextWindowSelectionMessage)
        }
        guard let targetWindow else {
            throw MCPError.invalidParams("No valid target window found")
        }
        return targetWindow
    }

    func resolveContextIDBindTarget(contextID: UUID, windowID: Int?, connectionPreferredWindowID: Int?) throws -> ResolvedBindTarget {
        let windows = windowStates.allWindows
        if let windowID, !windows.contains(where: { $0.windowID == windowID }) {
            let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
            throw MCPError.invalidParams("Unknown window_id \(windowID). Valid window IDs: \(validIDs)")
        }

        let matches = windows.compactMap { window -> ResolvedBindTarget? in
            guard windowID == nil || window.windowID == windowID else { return nil }
            guard let candidate = window.workspaceManager.bindingCandidate(forContextID: contextID) else { return nil }
            let tabName = window.workspaceManager.composeTabName(with: candidate.tabID) ?? contextID.uuidString
            return ResolvedBindTarget(
                windowID: window.windowID,
                workspaceID: candidate.workspaceID,
                workspaceName: candidate.workspaceName,
                tabID: candidate.tabID,
                tabName: tabName,
                repoPaths: candidate.repoPaths,
                matchedBy: "context_id",
                createdTab: false,
                normalizedWorkingDirs: nil
            )
        }

        guard !matches.isEmpty else {
            if let windowID {
                throw MCPError.invalidParams("Window \(windowID) does not actively show context_id '\(contextID.uuidString)'. Bind with working_dirs for the desired workspace's absolute roots, or use bind_context op=list to discover active context_id values.")
            }
            throw MCPError.invalidParams("No open RepoPrompt window actively shows context_id '\(contextID.uuidString)'. Bind with working_dirs for the desired workspace's absolute roots, or use bind_context op=list to discover active context_id values.")
        }

        guard let targetWindowID = Self.preferredContextIDBindWindowID(
            matchingWindowIDs: matches.map(\.windowID),
            connectionPreferredWindowID: connectionPreferredWindowID
        ), let target = matches.first(where: { $0.windowID == targetWindowID }) else {
            throw MCPError.internalError("Failed to select an active context_id bind target.")
        }
        return target
    }

    private nonisolated static func preferredContextIDBindWindowID(
        matchingWindowIDs: [Int],
        connectionPreferredWindowID: Int?
    ) -> Int? {
        guard !matchingWindowIDs.isEmpty else { return nil }
        if let connectionPreferredWindowID,
           matchingWindowIDs.contains(connectionPreferredWindowID)
        {
            return connectionPreferredWindowID
        }
        return matchingWindowIDs.min()
    }

    func test_resolveContextIDBindTarget(
        contextID: UUID,
        connectionPreferredWindowID: Int?
    ) throws -> (windowID: Int, workspaceID: UUID, tabID: UUID, repoPaths: [String]) {
        let target = try resolveContextIDBindTarget(
            contextID: contextID,
            windowID: nil,
            connectionPreferredWindowID: connectionPreferredWindowID
        )
        return (target.windowID, target.workspaceID, target.tabID, target.repoPaths)
    }

    func resolveWorkingDirsBindTarget(
        workingDirs: [String],
        windowID: Int?,
        createIfMissing: Bool,
        tabName: String?,
        connectionID: UUID?,
        invocationContext: ToolInvocationContext
    ) async throws -> WorkingDirsBindResolution {
        let windows = windowStates.allWindows
        if let windowID, !windows.contains(where: { $0.windowID == windowID }) {
            let validIDs = windows.map { String($0.windowID) }.joined(separator: ", ")
            throw MCPError.invalidParams("Unknown window_id \(windowID). Valid window IDs: \(validIDs)")
        }

        let normalizedWorkingDirs = WorkspaceManagerViewModel.normalizedExactWorkspaceDirectorySet(workingDirs)
        guard !normalizedWorkingDirs.isEmpty else {
            throw MCPError.invalidParams("working_dirs must contain at least one valid absolute directory path.")
        }

        if let resolution = try await resolveExistingWorkingDirsBindResolution(
            normalizedWorkingDirs: normalizedWorkingDirs,
            windowID: windowID,
            connectionID: connectionID,
            afterApproval: false
        ) {
            return resolution
        }

        guard createIfMissing else {
            throw MCPError.invalidParams(
                "No existing workspace exactly matches working_dirs [\(normalizedWorkingDirs.joined(separator: ", "))] and no workspace repo_paths superset contains those roots. Exact matching uses the full workspace repo_paths set (order-insensitive); superset fallback uses root-set membership only, not descendant paths. Retry with create_if_missing=true to create one."
            )
        }

        let approvalWindow = try await resolveWorkspaceApprovalWindow(requestedWindowID: windowID, openInNewWindow: true)
        let existingWorkspaces = await loadWorkspaceInventorySnapshot(
            from: approvalWindow.workspaceManager,
            includeHidden: true
        )
        let workspaceName = derivedWorkspaceName(
            normalizedWorkingDirs: normalizedWorkingDirs,
            creationNameHint: tabName,
            existingWorkspaces: existingWorkspaces
        )
        let clientID = invocationContext.metadata.clientName ?? "unknown-client"
        let approvalResult = await WorkspaceApprovalManager.shared.requestCreateWorkspaceApproval(
            clientID: clientID,
            workspaceName: workspaceName,
            windowID: approvalWindow.windowID
        )
        guard approvalResult.isApproved else {
            throw MCPError.invalidRequest("Workspace creation was denied by the user.")
        }

        if let resolution = try await resolveExistingWorkingDirsBindResolution(
            normalizedWorkingDirs: normalizedWorkingDirs,
            windowID: windowID,
            connectionID: connectionID,
            afterApproval: true
        ) {
            return resolution
        }

        let newWindow = try await openRoutingWindow()
        await newWindow.workspaceManager.awaitInitialized()
        let newWorkspace = try await createWorkspace(
            in: newWindow,
            name: workspaceName,
            repoPaths: normalizedWorkingDirs,
            switchToCreated: true
        )
        return WorkingDirsBindResolution(
            windowID: newWindow.windowID,
            workspaceID: newWorkspace.id,
            workspaceName: newWorkspace.name,
            repoPaths: newWorkspace.repoPaths,
            matchedBy: "working_dirs",
            createdWorkspace: true,
            normalizedWorkingDirs: normalizedWorkingDirs
        )
    }

    // ---------------------------------------------------------------------

    // MARK: Tools

    /// ---------------------------------------------------------------------
    nonisolated var tools: [Tool] {
        get async {
            await toolsCache.get()
        }
    }
}
