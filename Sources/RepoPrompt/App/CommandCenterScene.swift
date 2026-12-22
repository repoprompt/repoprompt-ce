import AppKit
import Combine
import Observation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import SwiftUI

/// Scene opening and exact existing-owner composition live here. Command Center itself creates no
/// WindowState and never registers a workspace window, restore claim, or routing endpoint.
@MainActor
final class CommandCenterWindowOpener {
    private let isEnabled: @MainActor () -> Bool
    private var open: (() -> Void)?
    private var pending = false

    init(isEnabled: @escaping @MainActor () -> Bool = { GlobalSettingsStore.shared.experimentalCommandCenter() }) {
        self.isEnabled = isEnabled
    }

    func install(_ open: @escaping () -> Void) {
        self.open = open
        if pending {
            pending = false
            if isEnabled() { open() }
        }
    }

    func show() {
        guard isEnabled() else { pending = false
            return
        }
        guard let open else { pending = true
            return
        }
        open()
    }
}

/// Keep unrelated settings and shortcut edits out of the Window command group.
@MainActor
@Observable
final class CommandCenterMenuItem {
    static let shared = CommandCenterMenuItem(settings: .shared, display: GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay)
    private(set) var title: String? {
        didSet {
            #if DEBUG
                titleChangeHandlerForTesting?(title)
            #endif
        }
    }

    @ObservationIgnored private var settingsObservation: SettingsSubscription?
    @ObservationIgnored private var displayObservation: AnyCancellable?

    #if DEBUG
        @ObservationIgnored private var titleChangeHandlerForTesting: ((String?) -> Void)?

        func setTitleChangeHandlerForTesting(_ handler: ((String?) -> Void)?) {
            titleChangeHandlerForTesting = handler
            handler?(title)
        }
    #endif

    init(settings: GlobalSettingsStore, display: KeyboardShortcutBindingDisplay) {
        func currentTitle() -> String? {
            settings.experimentalCommandCenter() ? display.title("Command Center", for: .showCommandCenter) : nil
        }
        title = currentTitle()
        let refresh: @MainActor () -> Void = { [weak self] in
            let updated = currentTitle()
            if self?.title != updated { self?.title = updated }
        }
        settingsObservation = settings.observeChanges { _ in
            RunLoop.main.perform { MainActor.assumeIsolated { refresh() } }
        }
        displayObservation = display.objectWillChange
            .receive(on: RunLoop.main)
            .sink { _ in refresh() }
    }
}

struct WindowMenuCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    private let commandCenter = CommandCenterMenuItem.shared

    var body: some Commands {
        CommandGroup(before: .windowList) {
            Button("MCP Connections…") {
                MCPBackgroundModeCoordinator.shared.showConnectionsDashboard()
            }
            if let title = commandCenter.title {
                Button(title) {
                    guard GlobalSettingsStore.shared.experimentalCommandCenter() else { return }
                    openWindow(id: "command-center")
                }
            }
        }
    }
}

/// Explicit selected-session loading, independent of every workspace window's selection. No new
/// view model, runtime, writer, observer identity or oversight link is constructed for presentation.
@MainActor
enum CommandCenterConversationHost {
    static func load(_ row: CommandCenterSessionRow) async -> CommandCenterConversationModel.LoadResult {
        await load(row, isEnabled: { GlobalSettingsStore.shared.experimentalCommandCenter() })
    }

    /// Scene entry uses the process app catalog. A bounded runtime fixture can supply its
    /// own catalog; this never substitutes for the canonical live-owner validation below.
    static func load(
        _ row: CommandCenterSessionRow, isEnabled: @escaping @MainActor () -> Bool,
        workspaceStore: DomainWorkspaceStore? = nil,
        sessionData: AgentSessionDataService = .shared
    ) async -> CommandCenterConversationModel.LoadResult {
        let manager = WindowStatesManager.shared
        guard isEnabled(), !Task.isCancelled, !manager.isTerminating else {
            return .unavailable("Command Center is disabled or the application is closing.")
        }
        let census = AgentSessionCarrierResolver.capture(
            windows: manager.allWindows, sessionIDs: [row.sessionID], includeRuntimeOwners: true
        )
        guard census.agrees(sessionID: row.sessionID, workspaceID: row.workspaceID) else {
            return .unavailable("This session has ambiguous owners. Open its workspace to resolve the duplicate.")
        }
        if let owner = census.presenter(sessionID: row.sessionID, workspaceID: row.workspaceID, tabID: row.tabID) {
            return .ready(source(for: owner, isEnabled: isEnabled))
        }
        guard census.uniqueRuntimeOwners[row.sessionID] == nil else {
            return .unavailable("This session's runtime moved or is being prepared. Select it again after the transition completes.")
        }
        switch detachedCanonicalWriter(for: row, census: census) {
        case let .ready(writer, host):
            return .ready(source(for: writer, host: host, fallbackTitle: row.name, isEnabled: isEnabled))
        case .unavailable:
            return .unavailable("This session's runtime moved or is being prepared. Select it again after the transition completes.")
        case .absent:
            break
        }
        guard !manager.sessionLinkHost.hasPreparedRuntime(row.sessionID) else {
            return .unavailable("This session's runtime moved or is being prepared. Select it again after the transition completes.")
        }
        // Browsing history must not materialize a runtime, even when its workspace is open.
        return await loadSaved(row, isEnabled: isEnabled, store: workspaceStore ?? AppDomainRuntimeComposition.shared.runtime.workspaceStore, sessionData: sessionData)
    }

    private static func loadSaved(
        _ row: CommandCenterSessionRow, isEnabled: @escaping @MainActor () -> Bool, store: DomainWorkspaceStore,
        sessionData: AgentSessionDataService
    ) async -> CommandCenterConversationModel.LoadResult {
        let catalog = await store.snapshot()
        guard isEnabled(), !Task.isCancelled, !WindowStatesManager.shared.isTerminating,
              !catalog.unavailableWorkspaceIDs.contains(row.workspaceID),
              let document = catalog.workspaces.first(where: { $0.document.workspaceID == row.workspaceID })?.document
        else { return .unavailable("This project's saved history is unavailable.") }
        do {
            let workspace = try WorkspaceModel.sessionWorkspace(from: document)
            guard let session = try await sessionData.readSavedConversation(
                id: row.sessionID, for: workspace
            ) else { return .unavailable("This saved conversation no longer exists.") }
            let current = await store.snapshot()
            guard isEnabled(), !Task.isCancelled, !WindowStatesManager.shared.isTerminating,
                  !current.unavailableWorkspaceIDs.contains(row.workspaceID),
                  current.workspaces.first(where: { $0.document.workspaceID == row.workspaceID })?.document.fileURL == document.fileURL
            else { return .unavailable("The project changed while loading. Select the session again.") }
            // A live owner may have appeared while disk I/O was suspended. Never show a saved
            // frame in place of its newer canonical state or silently select an ambiguous owner.
            let census = AgentSessionCarrierResolver.capture(
                windows: WindowStatesManager.shared.allWindows,
                sessionIDs: [row.sessionID], includeRuntimeOwners: true
            )
            guard census.agrees(sessionID: row.sessionID, workspaceID: row.workspaceID) else {
                return .unavailable("This session has ambiguous owners. Open its workspace to resolve the duplicate.")
            }
            if let owner = census.presenter(sessionID: row.sessionID, workspaceID: row.workspaceID, tabID: row.tabID) {
                return .ready(source(for: owner, isEnabled: isEnabled))
            }
            guard census.uniqueRuntimeOwners[row.sessionID] == nil else {
                return .unavailable("This session's runtime moved or is being prepared. Select it again after the transition completes.")
            }
            switch detachedCanonicalWriter(for: row, census: census) {
            case let .ready(writer, host):
                return .ready(source(for: writer, host: host, fallbackTitle: row.name, isEnabled: isEnabled))
            case .unavailable:
                return .unavailable("This session's runtime moved or is being prepared. Select it again after the transition completes.")
            case .absent:
                break
            }
            guard !WindowStatesManager.shared.sessionLinkHost.hasPreparedRuntime(row.sessionID) else {
                return .unavailable("This session's runtime moved or is being prepared. Select it again after the transition completes.")
            }
            return .saved(session, isCurrent: {
                let manager = WindowStatesManager.shared
                let current = AgentSessionCarrierResolver.capture(
                    windows: manager.allWindows, sessionIDs: [row.sessionID], includeRuntimeOwners: true
                )
                guard case .unavailable(.absent) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: row.sessionID) else {
                    return false
                }
                return !manager.sessionLinkHost.hasPreparedRuntime(row.sessionID)
                    && current.uniqueRuntimeOwners[row.sessionID] == nil
                    && current.agrees(sessionID: row.sessionID, workspaceID: row.workspaceID)
            })
        } catch is CancellationError {
            return .unavailable("Conversation loading cancelled.")
        } catch {
            return .unavailable("The saved conversation could not be read. No files were changed.")
        }
    }

    static func source(
        for owner: AgentSessionCarrierResolver.RuntimeOwner,
        isEnabled: @escaping @MainActor () -> Bool = { GlobalSettingsStore.shared.experimentalCommandCenter() }
    ) -> CommandCenterConversationModel.Source {
        let window = owner.location.window
        let session = owner.session
        let isCurrent: @MainActor () -> Bool = {
            isEnabled() && !WindowStatesManager.shared.isTerminating && !window.isClosing
                && SessionAdminWindows.isCurrent(owner)
                && session.currentRestorationBindingToken == owner.binding
                && session.permitsBoundOperationAndSave
        }
        return CommandCenterConversationModel.Source(
            isCurrent: isCurrent,
            snapshot: { limit in
                guard isCurrent(), !session.terminalCommitInProgress else { return nil }
                let display = CommandCenterConversationRows.build(
                    transcript: session.transcript, working: session.items,
                    limit: limit
                )
                return .init(
                    windowID: window.windowID, workspaceID: owner.location.workspaceID,
                    tabID: session.tabID, title: window.workspaceManager.workspace(withID: owner.location.workspaceID)?
                        .composeTabs.first(where: { $0.id == session.tabID && $0.activeAgentSessionID == owner.location.sessionID })?.name ?? owner.location.tab.name,
                    provider: "\(session.selectedAgent.displayName) · \(session.selectedModelRaw)",
                    runState: session.runState.rawValue,
                    rows: display.rows, hasEarlierRows: display.hasEarlier,
                    hasPendingInteraction: session.hasPendingQuestionUI || session.pendingApproval != nil
                        || session.pendingPermissionsRequest != nil || session.pendingApplyEditsReview != nil
                        || session.pendingWorktreeMergeReview != nil || session.pendingCodexHookReview != nil
                )
            },
            observeChanges: { session.observeStateAndMonitorReadinessChanges($0) }
        )
    }

    private enum DetachedResolution {
        case ready(AgentSessionRuntimeStore.Writer, AgentSessionRuntimeHost)
        case unavailable
        case absent
    }

    private static func detachedCanonicalWriter(
        for row: CommandCenterSessionRow,
        census: AgentSessionCarrierResolver.Snapshot
    ) -> DetachedResolution {
        switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: row.sessionID) {
        case .unavailable(.absent):
            return .absent
        case .conflicting, .unavailable:
            return .unavailable
        case let .unique(writer):
            guard writer.identity.workspaceID == row.workspaceID,
                  AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer),
                  let host = writer.scope.executableHost,
                  writer.session.permitsBoundOperationAndSave,
                  census.affectedWorkspaceIDs(for: row.sessionID).allSatisfy({ $0 == row.workspaceID })
            else { return .unavailable }
            return .ready(writer, host)
        }
    }

    static func source(
        for writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost,
        fallbackTitle: String,
        isEnabled: @escaping @MainActor () -> Bool = { GlobalSettingsStore.shared.experimentalCommandCenter() }
    ) -> CommandCenterConversationModel.Source {
        let session = writer.session
        let sessionID = writer.identity.sessionID
        let workspaceID = writer.identity.workspaceID
        let binding = session.currentRestorationBindingToken
        let isCurrent: @MainActor () -> Bool = {
            guard isEnabled(), !WindowStatesManager.shared.isTerminating,
                  writer.isCurrent,
                  AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer),
                  writer.scope.executableHost === host,
                  session.currentRestorationBindingToken == binding,
                  session.permitsBoundOperationAndSave
            else { return false }
            let census = AgentSessionCarrierResolver.capture(
                windows: WindowStatesManager.shared.allWindows, sessionIDs: [sessionID]
            )
            return census.agrees(sessionID: sessionID, workspaceID: workspaceID)
        }
        return CommandCenterConversationModel.Source(
            isCurrent: isCurrent,
            snapshot: { limit in
                guard isCurrent(), !session.terminalCommitInProgress else { return nil }
                let display = CommandCenterConversationRows.build(
                    transcript: session.transcript, working: session.items,
                    limit: limit
                )
                let title = AgentMCPCanonicalSessionResolver.displayName(for: writer, fallback: fallbackTitle)
                return .init(
                    windowID: nil, workspaceID: workspaceID,
                    tabID: session.tabID, title: title,
                    provider: "\(session.selectedAgent.displayName) · \(session.selectedModelRaw)",
                    runState: session.runState.rawValue,
                    rows: display.rows, hasEarlierRows: display.hasEarlier,
                    hasPendingInteraction: session.hasPendingQuestionUI || session.pendingApproval != nil
                        || session.pendingPermissionsRequest != nil || session.pendingApplyEditsReview != nil
                        || session.pendingWorktreeMergeReview != nil || session.pendingCodexHookReview != nil
                )
            },
            observeChanges: { session.observeStateAndMonitorReadinessChanges($0) }
        )
    }
}

@MainActor
enum CommandCenterNavigation {
    private enum NavigationFailure: Error { case unavailable(String) }

    /// Explicit Open & Send only. This creates a NEW visible window; it never switches an
    /// existing window, follows a first-window fallback, or allocates a hidden runtime owner.
    static func openNewDestination(workspaceID: UUID) async throws -> WindowState {
        let manager = WindowStatesManager.shared
        guard GlobalSettingsStore.shared.experimentalCommandCenter(), !manager.isTerminating, !Task.isCancelled else { throw CancellationError() }
        let target = try await manager.openNewMainWindow()
        await target.awaitWorkspaceRoutingReadiness()
        guard !Task.isCancelled, GlobalSettingsStore.shared.experimentalCommandCenter(), !target.isClosing,
              manager.window(withID: target.windowID) === target,
              let workspace = target.workspaceManager.workspace(withID: workspaceID) else { throw AgentSessionLaneDestinationFailure.destinationChanged }
        let result = await target.workspaceManager.requestWorkspaceSwitch(to: workspace, saveState: true)
        guard result.didSwitch, !Task.isCancelled, !target.isClosing, target.workspaceManager.activeWorkspaceID == workspaceID else { throw AgentSessionLaneDestinationFailure.destinationChanged }
        return target
    }

    private static func selectTarget(workspaceID: UUID, session: CommandCenterSessionRow?) async throws -> WindowState {
        let manager = WindowStatesManager.shared
        guard await manager.workspaceNavigation.begin(workspaceID) else { throw CancellationError() }
        defer { manager.workspaceNavigation.end(workspaceID) }
        await manager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: workspaceID)
        func destination() throws -> WindowState? {
            guard !Task.isCancelled, !manager.isTerminating, GlobalSettingsStore.shared.experimentalCommandCenter() else {
                throw CancellationError()
            }
            if let session, let owner = CommandCenterSubmissionHost.owner(session.id),
               owner.location.window.workspaceManager.activeWorkspaceID == workspaceID,
               manager.window(withID: owner.location.window.windowID) === owner.location.window
            {
                return owner.location.window
            }
            let windows = CommandCenterSubmissionHost.destinations(projectID: workspaceID)
            guard windows.count < 2 else { throw NavigationFailure.unavailable("More than one window has this project open. Choose a workspace window.") }
            return windows.first
        }
        let target: WindowState
        if let current = try destination() {
            target = current
        } else {
            let opened = try await manager.openNewMainWindow(matchingRestoreWorkspaceID: workspaceID)
            var claimed = false
            defer { if !claimed { opened.discardUnusedNavigationWindow() } }
            await opened.awaitWorkspaceRoutingReadiness()
            await manager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: workspaceID, openedWindowID: opened.windowID)
            if let current = try destination() {
                target = current
            } else {
                guard !opened.isClosing, !opened.hasUnfinishedRestoreExecution,
                      opened.workspaceManager.activeWorkspaceID == nil,
                      let workspace = opened.workspaceManager.workspace(withID: workspaceID)
                else {
                    throw NavigationFailure.unavailable("Workspace could not be loaded.")
                }
                let result = await opened.workspaceManager.requestWorkspaceSwitch(to: workspace, saveState: true)
                guard result.didSwitch else { throw NavigationFailure.unavailable(result.message ?? "Workspace switch refused") }
                target = opened
            }
            claimed = target === opened
        }
        return target
    }

    static func open(workspaceID: UUID, session: CommandCenterSessionRow? = nil) async -> String? {
        let manager = WindowStatesManager.shared
        guard !Task.isCancelled, GlobalSettingsStore.shared.experimentalCommandCenter() else { return "Command Center is disabled" }
        guard !manager.isTerminating else { return "Application is shutting down" }
        let catalog = await AppDomainRuntimeComposition.shared.runtime.workspaceStore.snapshot()
        guard !Task.isCancelled, GlobalSettingsStore.shared.experimentalCommandCenter() else { return "Command Center is disabled" }
        guard catalog.workspaces.contains(where: { $0.document.workspaceID == workspaceID }),
              !catalog.unavailableWorkspaceIDs.contains(workspaceID)
        else { return "Workspace is unavailable" }
        do {
            let target = try await selectTarget(workspaceID: workspaceID, session: session)
            guard !Task.isCancelled, GlobalSettingsStore.shared.experimentalCommandCenter() else { return "Command Center is disabled" }
            guard !target.isClosing, !target.hasUnfinishedRestoreExecution, !target.workspaceManager.isSwitchingWorkspace,
                  target.workspaceManager.activeWorkspaceID == workspaceID else { return "Workspace is no longer available." }
            if let session {
                guard let tabID = session.tabID else { return "Session has no saved context; open it from workspace history" }
                let result = await AppDeepLinkRouter.shared.route(agentSession: AgentSessionDeepLinkRoute(
                    windowID: target.windowID, workspaceID: workspaceID, tabID: tabID, sessionID: session.sessionID
                ))
                return result == .routed ? nil : "Session could not be revealed: \(result)"
            }
            target.focusWindowIfPossible()
            NSApp?.activate(ignoringOtherApps: true)
            return nil
        } catch let NavigationFailure.unavailable(message) {
            return message
        } catch {
            return "Could not open workspace: \(error.localizedDescription)"
        }
    }
}
