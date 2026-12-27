import AppKit
import Foundation
import RepoPromptDomainRuntime
import RepoPromptWorkspaceCore

@MainActor
final class AppDeepLinkRouter {
    private struct WorkspaceCandidateRepresentation {
        enum Source {
            case authority
            case pendingPersistentPublication(PendingPersistentWorkspacePublication)
            case ephemeralLiveWindow
        }

        let workspace: WorkspaceModel
        let targetWindow: WindowState
        let source: Source
    }

    static let shared = AppDeepLinkRouter()

    private let windowStatesManager: WindowStatesManager
    private let workspaceStore: DomainWorkspaceStore?
    private let oversightPreview: (@MainActor ([AgentOversightDeepLinkOperation]) async -> Void)?
    private lazy var oversightConfirmation = AppOversightConfirmation(manager: windowStatesManager)

    private init() {
        windowStatesManager = WindowStatesManager.shared
        workspaceStore = nil
        oversightPreview = nil
    }

    init(
        windowStatesManager: WindowStatesManager,
        workspaceStore: DomainWorkspaceStore? = nil,
        oversightPreview: (@MainActor ([AgentOversightDeepLinkOperation]) async -> Void)? = nil
    ) {
        self.windowStatesManager = windowStatesManager
        self.workspaceStore = workspaceStore
        self.oversightPreview = oversightPreview
    }

    func route(url: URL) async {
        await route(url: url, preferredLegacyWindow: nil)
    }

    func route(url: URL, preferredLegacyWindow: WindowState?) async {
        switch AppDeepLinkRoute.parse(url: url) {
        case let .route(.legacyURL(legacyURL)):
            await routeLegacyURL(legacyURL, preferredWindow: preferredLegacyWindow)
        case let .route(.agentSession(route)):
            await routeAgentSession(route, sourceURL: url)
        case let .route(.agentOversight(operations)):
            if let oversightPreview {
                await oversightPreview(operations)
            } else {
                await oversightConfirmation.present(operations, showPanel: true)
            }
        case .invalidScopedRoute:
            NSApp.activate(ignoringOtherApps: true)
        case let .route(.workspace(route)):
            await routeWorkspace(route, sourceURL: url)
        case let .route(.sessionLookup(route)):
            await routeSessionLookup(route, sourceURL: url)
        case .invalidSessionLookupRoute, .invalidOversightRoute, .invalidWorkspaceRoute, .unsupported:
            return
        }
    }

    func route(notificationUserInfo userInfo: [AnyHashable: Any]) async {
        guard let route = AppDeepLinkRoute.parse(notificationUserInfo: userInfo) else {
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        switch route {
        case let .agentSession(agentRoute):
            await self.route(notificationRoute: agentRoute)
        case .workspace, .agentOversight, .sessionLookup:
            return
        case .legacyURL:
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Notification click routing. Unlike in-app `route(agentSession:)`, a click that arrives before any
    /// window is live (cold launch from the notification, or MCP background mode) queues the route URL;
    /// `WindowStatesManager.registerWindowState` drains it once a window registers.
    func route(notificationRoute route: AgentSessionDeepLinkRoute?) async {
        guard let route else {
            NSApp?.activate(ignoringOtherApps: true)
            return
        }
        let liveWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
        guard !liveWindows.isEmpty else {
            windowStatesManager.pendingURLs.append(route.url)
            NSApp?.activate(ignoringOtherApps: true)
            if MCPBackgroundModeCoordinator.shared.isBackgrounded {
                MCPBackgroundModeCoordinator.shared.restore()
            }
            return
        }
        _ = await self.route(agentSession: route)
    }

    func route(
        agentSession route: AgentSessionDeepLinkRoute, canReadRunningTranscript: Bool = false
    ) async -> AgentSessionRouteResult {
        await routeAgentSession(route, sourceURL: nil, canReadRunningTranscript: canReadRunningTranscript)
    }

    func routeLoadedAgentSession(sessionID: UUID) async {
        await Self.routeLoadedAgentSession(sessionID: sessionID, resolve: { sessionID in
            self.windowStatesManager.sessionLinkHost.agentSessionLinkCandidates(
                forSessionIDs: [sessionID], includeLocation: false
            )[sessionID] ?? []
        }, isAvailable: { candidate in
            guard let window = self.windowStatesManager.allWindows.first(where: {
                $0.windowID == candidate.windowID && !$0.isClosing
            }), window.workspaceManager.isInitialized,
            let workspace = window.workspaceManager.activeWorkspace,
            workspace.id == candidate.workspaceID else { return false }
            return workspace.composeTabs.contains {
                $0.id == candidate.tabID && $0.activeAgentSessionID == sessionID
            }
        }, prepareNavigation: { route in
            guard let window = self.windowStatesManager.allWindows.first(where: {
                $0.windowID == route.windowID && !$0.isClosing
            }) else { return }
            if window.promptManager.activeComposeTabID != route.tabID {
                await window.promptManager.switchComposeTab(route.tabID)
            }
        }, navigate: { route in
            guard let window = self.windowStatesManager.allWindows.first(where: {
                $0.windowID == route.windowID && !$0.isClosing
            }), window.promptManager.activeComposeTabID == route.tabID else { return }
            Self.revealWindow(window)
        })
    }

    static func revealWindow(_ window: WindowState) {
        let background = MCPBackgroundModeCoordinator.shared
        revealLoadedSession(
            minimized: window.nsWindow?.isMiniaturized == true,
            backgrounded: background.backgroundedWindowID == window.windowID,
            deminiaturize: { window.nsWindow?.deminiaturize(nil) },
            restore: background.restore, focus: window.focusWindowIfPossible
        )
    }

    static func revealLoadedSession(
        minimized: Bool, backgrounded: Bool,
        deminiaturize: () -> Void, restore: () -> Void, focus: () -> Void
    ) {
        if minimized { deminiaturize() }
        if backgrounded { restore() } else { focus() }
    }

    static func routeLoadedAgentSession(
        sessionID: UUID,
        resolve: (UUID) -> [AgentSessionLinkEndpointCandidate],
        isAvailable: (AgentSessionLinkEndpointCandidate) -> Bool,
        prepareNavigation: (AgentSessionDeepLinkRoute) async -> Void = { _ in },
        navigate: (AgentSessionDeepLinkRoute) -> Void
    ) async {
        let matches = resolve(sessionID)
        guard matches.count == 1, let candidate = matches.first, candidate.sessionID == sessionID,
              !candidate.isClosing, !candidate.isDeletionInProgress,
              candidate.eligibilityInput.hasLoadedPersistedState, !candidate.bindingTransitionInProgress,
              isAvailable(candidate) else { return }
        let route = AgentSessionDeepLinkRoute(
            windowID: candidate.windowID, workspaceID: candidate.workspaceID,
            tabID: candidate.tabID, sessionID: sessionID
        )
        await prepareNavigation(route)
        // Switching tabs suspends. Never let an older badge click restore a binding replaced
        // during that suspension; the final check and focus have no intervening actor hop.
        let refreshed = resolve(sessionID)
        guard refreshed.count == 1, let current = refreshed.first,
              current.windowID == candidate.windowID, current.workspaceID == candidate.workspaceID,
              current.tabID == candidate.tabID, current.sessionID == candidate.sessionID,
              current.persistentBindingGeneration == candidate.persistentBindingGeneration,
              current.bindingTransitionGeneration == candidate.bindingTransitionGeneration,
              current.restorationReadiness == candidate.restorationReadiness,
              !current.isClosing, !current.isDeletionInProgress,
              current.eligibilityInput.hasLoadedPersistedState, !current.bindingTransitionInProgress,
              isAvailable(current) else { return }
        navigate(route)
    }

    private func routeLegacyURL(_ url: URL, preferredWindow: WindowState?) async {
        let targetWindow: WindowState? = if let preferredWindow, !preferredWindow.isClosing {
            preferredWindow
        } else {
            legacyTargetWindow(for: url)
        }

        guard let targetWindow else {
            windowStatesManager.pendingURLs.append(url)
            return
        }
        guard let command = targetWindow.decodeOpenCommand(from: url) else {
            targetWindow.handleIncomingURL(url)
            return
        }
        await routeOpenCommand(
            command,
            sourceURL: url,
            receivingWindow: targetWindow,
            attemptedWindowIDs: [targetWindow.windowID]
        )
    }

    private func routeOpenCommand(
        _ command: AppCommand,
        sourceURL: URL,
        receivingWindow: WindowState,
        attemptedWindowIDs: Set<Int>
    ) async {
        guard let folderPath = command.folderPath, !folderPath.isEmpty else {
            receivingWindow.enqueueCommand(command)
            return
        }

        let routingCatalog = await receivingWindow.workspaceManager.workspaceRoutingCatalogSnapshot()
        guard !Task.isCancelled else { return }
        let liveWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
        guard liveWindows.contains(where: { $0 === receivingWindow }) else {
            await rerouteOpenCommand(
                command,
                sourceURL: sourceURL,
                attemptedWindowIDs: attemptedWindowIDs
            )
            return
        }
        guard let routingCatalog else {
            receivingWindow.enqueueCommand(
                command,
                folderRoute: .unresolved(
                    expectedRoot: WorkspaceRootSetKey(paths: [folderPath])
                )
            )
            return
        }
        let expectedRoot = WorkspaceRootSetKey(paths: [folderPath])
        let admitsEphemeral = command.ephemeral == true || command.persist == false
        var candidateRepresentations: [UUID: WorkspaceCandidateRepresentation] = [:]

        // Persistent candidates come from one runtime-owned catalog snapshot. An authority-absent
        // persistent model is visible only while its exact creation task has a retained publication
        // token; live-window supplementation is otherwise restricted to ephemeral workspaces.
        for workspace in routingCatalog {
            candidateRepresentations[workspace.id] = WorkspaceCandidateRepresentation(
                workspace: workspace,
                targetWindow: receivingWindow,
                source: .authority
            )
        }
        for window in liveWindows {
            for workspace in window.workspaceManager.workspaces
                where !workspace.isEphemeral && candidateRepresentations[workspace.id] == nil
            {
                guard let publication = window.workspaceManager.pendingPersistentWorkspacePublication(
                    workspaceID: workspace.id,
                    exactRoot: expectedRoot
                ) else { continue }
                candidateRepresentations[workspace.id] = WorkspaceCandidateRepresentation(
                    workspace: workspace,
                    targetWindow: window,
                    source: .pendingPersistentPublication(publication)
                )
            }
            if admitsEphemeral,
               let activeWorkspace = window.workspaceManager.activeWorkspace,
               activeWorkspace.isEphemeral,
               candidateRepresentations[activeWorkspace.id] == nil
            {
                candidateRepresentations[activeWorkspace.id] = WorkspaceCandidateRepresentation(
                    workspace: activeWorkspace,
                    targetWindow: window,
                    source: .ephemeralLiveWindow
                )
            }
        }

        let candidates = candidateRepresentations.values.map(\.workspace)
        guard let winner = WorkspaceFolderOpenResolver.bestEligibleMatch(
            forFolderPath: folderPath,
            in: candidates,
            admittingEphemeral: admitsEphemeral
        ),
            let winningRepresentation = candidateRepresentations[winner.id]
        else {
            receivingWindow.enqueueCommand(
                command,
                folderRoute: .unresolved(
                    expectedRoot: WorkspaceRootSetKey(paths: [folderPath])
                )
            )
            return
        }

        let targetWindow: WindowState = if case .pendingPersistentPublication = winningRepresentation.source {
            winningRepresentation.targetWindow
        } else if command.focus == true,
                  let activeWindow = liveWindows.first(where: { window in
                      guard let activeWorkspace = window.workspaceManager.activeWorkspace,
                            activeWorkspace.id == winner.id
                      else { return false }
                      return WorkspaceFolderOpenResolver.containsExactRoot(
                          folderPath,
                          in: activeWorkspace
                      )
                  })
        {
            activeWindow
        } else {
            winningRepresentation.targetWindow
        }

        guard !targetWindow.isClosing else {
            await rerouteOpenCommand(
                command,
                sourceURL: sourceURL,
                attemptedWindowIDs: attemptedWindowIDs.union([targetWindow.windowID])
            )
            return
        }
        let folderRoute: FolderRouteState = switch winningRepresentation.source {
        case .authority:
            .authorityExactRoot(expectedRoot: expectedRoot)
        case let .pendingPersistentPublication(publication):
            .pendingPersistentPublication(publication)
        case .ephemeralLiveWindow:
            .ephemeralLiveWindowSupplement(
                workspaceID: winner.id,
                expectedRoot: expectedRoot
            )
        }
        targetWindow.enqueueCommand(command, folderRoute: folderRoute)
    }

    private func rerouteOpenCommand(
        _ command: AppCommand,
        sourceURL: URL,
        attemptedWindowIDs: Set<Int>
    ) async {
        guard let retryWindow = legacyTargetWindow(
            for: sourceURL,
            excluding: attemptedWindowIDs
        ) else {
            windowStatesManager.pendingURLs.append(sourceURL)
            return
        }
        await routeOpenCommand(
            command,
            sourceURL: sourceURL,
            receivingWindow: retryWindow,
            attemptedWindowIDs: attemptedWindowIDs.union([retryWindow.windowID])
        )
    }

    private func legacyTargetWindow(
        for url: URL,
        excluding attemptedWindowIDs: Set<Int> = []
    ) -> WindowState? {
        let liveWindows = windowStatesManager.allWindows.filter {
            !$0.isClosing && !attemptedWindowIDs.contains($0.windowID)
        }
        switch Self.legacyWindowPreference(for: url) {
        case .earliest:
            return liveWindows.first
        case .latest:
            return liveWindows.last
        }
    }

    private func routeSessionLookup(_ route: AgentSessionLookupDeepLinkRoute, sourceURL: URL) async {
        let id = route.workspaceID
        let sessionID = route.sessionID
        func available() -> Bool {
            !Task.isCancelled && !windowStatesManager.isTerminating
        }
        guard available() else { return }
        let windows = windowStatesManager.allWindows.filter { !$0.isClosing }
        guard !windows.isEmpty else {
            windowStatesManager.pendingURLs.append(sourceURL)
            return
        }
        guard await windowStatesManager.workspaceNavigation.begin(id) else { return }
        defer { windowStatesManager.workspaceNavigation.end(id) }
        await windowStatesManager.awaitInitialCatalogForWorkspaceRoutingIfNeeded(workspaceID: id)
        guard available() else { return }
        await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id)
        guard available() else { return }

        func eligible(_ window: WindowState) -> Bool {
            available() && !window.isClosing && !window.hasUnfinishedRestoreExecution
                && window.workspaceManager.isInitialized && !window.workspaceManager.isSwitchingWorkspace
                && window.workspaceManager.activeWorkspaceSwitch == nil
                && windowStatesManager.allWindows.contains { $0 === window }
        }
        func showing(_ window: WindowState) -> Bool {
            eligible(window) && window.workspaceManager.activeWorkspaceID == id
                && window.workspaceManager.activeWorkspace?.composeTabsDecodeWasLossy == false
        }
        func carriers(includeWriters: Bool = true) -> AgentSessionCarrierResolver.Snapshot {
            AgentSessionCarrierResolver.capture(
                windows: windowStatesManager.allWindows.filter { !$0.isClosing },
                sessionIDs: [sessionID], includeRuntimeOwners: includeWriters
            )
        }
        func live(_ sessionID: UUID) -> [AgentSessionLinkEndpointCandidate] {
            let census = carriers()
            guard census.agrees(sessionID: sessionID, workspaceID: id) else { return [] }
            // Two presentations can agree about one runtime. Only the current
            // writer can receive a focus request, never a stale window hint.
            if let owner = census.presenter(sessionID: sessionID, workspaceID: id) {
                let viewModel = owner.location.window.agentModeViewModel
                let candidates = viewModel.agentSessionLinkCandidates(forSessionIDs: [sessionID], includeLocation: false)
                return (candidates[sessionID] ?? []).filter { $0.tabID == owner.location.tab.id }
            }
            return windowStatesManager.allWindows.filter { !$0.isClosing && $0.workspaceManager.activeWorkspaceID == id }.flatMap {
                $0.agentModeViewModel.agentSessionLinkCandidates(forSessionIDs: [sessionID], includeLocation: false)[sessionID] ?? []
            }
        }
        func hasOpenCarrier(tabID: UUID, presenter: WindowState? = nil) -> Bool {
            // During hydration the destination itself can have a pending writer.
            // Keep checking the global placement while the runtime fences its commit.
            let census = carriers(includeWriters: presenter != nil)
            guard census.agrees(sessionID: sessionID, workspaceID: id) else { return false }
            let owner = census.presenter(sessionID: sessionID, workspaceID: id, tabID: tabID)
            let allowsReplicas = presenter != nil && owner?.location.window === presenter
            var count = 0
            func matches(_ tab: ComposeTabState) -> Bool {
                tab.id == tabID || tab.activeAgentSessionID == sessionID
            }
            for scene in windowStatesManager.allWindows where !scene.isClosing && scene.workspaceManager.activeWorkspaceID == id {
                guard let workspace = scene.workspaceManager.activeWorkspace, !workspace.composeTabsDecodeWasLossy else { return false }
                let opened = workspace.composeTabs.filter(matches)
                let stashed = workspace.stashedTabs.filter { matches($0.tab) }
                guard opened.count + stashed.count <= 1 else { return false }
                if let stash = stashed.first {
                    guard !allowsReplicas, workspace.stashedTabs.count(where: { $0.id == stash.id }) == 1 else { return false }
                }
                if allowsReplicas, let tab = opened.first, tab.id != tabID || tab.activeAgentSessionID != sessionID { return false }
                count += opened.count + stashed.count
            }
            return count == 1 || (allowsReplicas && count > 1)
        }
        func focus(_ window: WindowState, tabID: UUID) {
            guard showing(window), window.promptManager.activeComposeTabID == tabID,
                  window.agentModeViewModel.sessions[tabID]?.activeAgentSessionID == sessionID else { return }
            if MCPBackgroundModeCoordinator.shared.backgroundedWindowID == window.windowID {
                MCPBackgroundModeCoordinator.shared.restore()
            } else {
                if window.nsWindow?.isMiniaturized == true { window.nsWindow?.deminiaturize(nil) }
                window.focusWindowIfPossible()
            }
            if route.interactionID != nil, showing(window), window.promptManager.activeComposeTabID == tabID,
               window.agentModeViewModel.sessions[tabID]?.activeAgentSessionID == sessionID
            {
                window.agentModeViewModel.notificationAttention.revealRequests.send(tabID)
            }
        }
        func navigateExact(_ window: WindowState, tabID: UUID) async {
            guard let original = window.workspaceManager.activeWorkspace,
                  await window.navigateAgentDeepLinkTab(
                      tabID, sessionID: sessionID, workspaceID: id, workspaceLink: true,
                      lookupIsCurrent: {
                          guard showing(window), let current = window.workspaceManager.activeWorkspace,
                                AgentSavedSessionTargetLoader.sameStorage(original, current) else { return false }
                          return hasOpenCarrier(tabID: tabID)
                              && window.agentModeViewModel.preparedSessionRuntimes?.hasPreparedRuntime(sessionID) != true
                      }
                  ) == .routed else { return }
            let final = live(sessionID)
            guard final.count == 1, final.first?.windowID == window.windowID, final.first?.tabID == tabID,
                  final.first?.eligibilityInput.hasLoadedPersistedState == true, final.first?.bindingTransitionInProgress == false,
                  final.first?.isDeletionInProgress == false else { return }
            focus(window, tabID: tabID)
        }
        func navigateLive() async -> Bool {
            guard available(), carriers().agrees(sessionID: sessionID, workspaceID: id) else { return true }
            let matches = live(sessionID)
            guard !matches.isEmpty else { return false }
            guard matches.count == 1, let match = matches.first,
                  let window = windowStatesManager.allWindows.first(where: { $0.windowID == match.windowID }) else { return true }
            guard showing(window), !match.isDeletionInProgress, !match.bindingTransitionInProgress,
                  hasOpenCarrier(tabID: match.tabID, presenter: match.eligibilityInput.hasLoadedPersistedState ? window : nil) else { return true }
            if !match.eligibilityInput.hasLoadedPersistedState {
                // A restored but unhydrated tab is already the exact carrier; do not redirect it.
                await navigateExact(window, tabID: match.tabID)
                return true
            }
            await Self.routeLoadedAgentSession(sessionID: sessionID, resolve: live, isAvailable: {
                $0.windowID == window.windowID && $0.workspaceID == id && showing(window) && hasOpenCarrier(tabID: match.tabID, presenter: window)
            }, prepareNavigation: { target in
                if window.promptManager.activeComposeTabID != target.tabID {
                    await window.promptManager.switchComposeTab(target.tabID)
                }
            }, navigate: { target in
                focus(window, tabID: target.tabID)
            })
            return true
        }
        func canonicalWorkspace() async -> WorkspaceModel? {
            let store = workspaceStore ?? AppDomainRuntimeComposition.shared.runtime.workspaceStore
            guard let snapshot = await store.canonicalWorkspaceSnapshot(id), snapshot.health.acceptsMutations,
                  let workspace = try? WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                      documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL,
                      preserveUnreadableDocument: false
                  ), workspace.id == id, !workspace.isEphemeral, !workspace.composeTabsDecodeWasLossy,
                  workspace.consolidatedIntoWorkspaceID == nil else { return nil }
            return workspace
        }
        let canonical = route.opensWorkspace ? await canonicalWorkspace() : nil
        guard available(), !route.opensWorkspace || canonical != nil else { return }
        if await navigateLive() { return }
        let savedWorkspace = if let canonical { canonical } else { await canonicalWorkspace() }
        guard let workspace = savedWorkspace, available() else { return }
        let saved = await AgentSavedSessionTargetLoader.load(
            sessionID: sessionID, workspaces: [workspace],
            readRecord: { try await AgentSessionDataService.shared.metadataRecordForSessionID($0, for: $1) },
            currentMetadata: { _ in nil }, currentWorkspace: { _ in workspace },
            isAvailable: available, isCurrent: { Self.matchesSavedCarrier($0, in: workspace) }
        )
        guard available() else { return }
        if await navigateLive() { return }
        guard case let .success(target) = saved,
              let current = await canonicalWorkspace(), current == workspace,
              Self.matchesSavedCarrier(target, in: current), available() else { return }
        if await navigateLive() { return }

        func matchingWindow() -> WindowState? {
            let matches = windowStatesManager.allWindows.filter { window in
                guard showing(window), let active = window.workspaceManager.activeWorkspace else { return false }
                return Self.matchesSavedCarrier(target, in: active)
            }
            return matches.first { $0.windowID == route.windowID } ?? matches.first
        }
        let window: WindowState
        if let existing = matchingWindow() {
            window = existing
        } else {
            guard !windowStatesManager.allWindows.contains(where: showing) else { return }
            // A catalog match is not permission to replace the workspace in an existing scene.
            guard let opened = try? await windowStatesManager.openNewMainWindow(matchingRestoreWorkspaceID: id) else { return }
            var claimed = false
            defer { if !claimed { opened.discardUnusedNavigationWindow() } }
            await opened.awaitWorkspaceRoutingReadiness()
            await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id, openedWindowID: opened.windowID)
            guard eligible(opened) else { return }
            if let existing = matchingWindow() {
                claimed = existing === opened
                window = existing
            } else {
                guard opened.workspaceManager.activeWorkspace == nil,
                      let latest = await canonicalWorkspace(), latest == current, eligible(opened),
                      Self.matchesSavedCarrier(target, in: latest),
                      carriers().agrees(sessionID: sessionID, workspaceID: id),
                      opened.workspaceManager.activeWorkspace == nil,
                      !windowStatesManager.allWindows.contains(where: showing),
                      await opened.workspaceManager.requestWorkspaceSwitch(
                          to: latest, saveState: true, reason: "sessionLookupDeepLink", silent: true
                      ).didSwitch else { return }
                claimed = true
                window = opened
            }
        }
        if await navigateLive() { return }
        guard showing(window), let active = window.workspaceManager.activeWorkspace,
              Self.matchesSavedCarrier(target, in: active) else { return }
        await navigateExact(window, tabID: target.tab.id)
    }

    private static func matchesSavedCarrier(_ target: AgentSavedSessionTargetLoader.Target, in workspace: WorkspaceModel) -> Bool {
        guard !workspace.composeTabsDecodeWasLossy, AgentSavedSessionTargetLoader.sameStorage(target.workspace, workspace),
              let tab = target.carrier(in: workspace) else { return false }
        if let stash = target.stashedTabID, workspace.stashedTabs.count(where: { $0.id == stash }) != 1 { return false }
        return tab.activeAgentSessionID == target.tab.activeAgentSessionID
    }

    private func routeWorkspace(_ route: WorkspaceDeepLinkRoute, sourceURL: URL) async {
        let id = route.workspaceID
        guard !windowStatesManager.isTerminating, !Task.isCancelled else { return }
        guard windowStatesManager.allWindows.contains(where: { !$0.isClosing }) else {
            windowStatesManager.pendingURLs.append(sourceURL)
            return
        }
        guard await windowStatesManager.workspaceNavigation.begin(id) else { return }
        defer { windowStatesManager.workspaceNavigation.end(id) }
        await windowStatesManager.awaitInitialCatalogForWorkspaceRoutingIfNeeded(workspaceID: id)
        guard !windowStatesManager.isTerminating, !Task.isCancelled else { return }

        func isShowing(_ window: WindowState) -> Bool {
            !window.isClosing && window.workspaceManager.isInitialized && !window.workspaceManager.isSwitchingWorkspace
                && window.workspaceManager.activeWorkspaceSwitch == nil && window.workspaceManager.activeWorkspaceID == id
        }
        func matchingWindow() -> WindowState? {
            guard !windowStatesManager.isLoadingWindowRestoreSnapshot else { return nil }
            let ordered = NSApp?.orderedWindows ?? []
            var positions: [ObjectIdentifier: Int] = [:]
            for (index, window) in ordered.enumerated() {
                let key = ObjectIdentifier(window.sheetParent ?? window)
                if positions[key] == nil { positions[key] = index }
            }
            if let sessionID = route.sessionID, let tabID = route.tabID {
                let census = AgentSessionCarrierResolver.capture(
                    windows: windowStatesManager.allWindows, sessionIDs: [sessionID], includeRuntimeOwners: true
                )
                if let owner = census.presenter(sessionID: sessionID, workspaceID: id, tabID: tabID),
                   isShowing(owner.location.window), !owner.location.window.hasUnfinishedRestoreExecution
                {
                    return owner.location.window
                }
            }
            return Self.preferredWorkspaceWindow(windowStatesManager.allWindows) { window in
                guard isShowing(window), !window.hasUnfinishedRestoreExecution, let native = window.nsWindow else { return nil }
                let displaysHint = route.tabID.map { tab in
                    window.promptManager.activeComposeTabID == tab && (
                        route.sessionID == nil
                            || window.agentModeViewModel.isAgentSessionDisplayed(tabID: tab, sessionID: route.sessionID)
                    )
                } ?? false
                return (displaysHint ? 0 : 1, positions[ObjectIdentifier(native)] ?? Int.max, window.windowID)
            }
        }

        await Self.routeWorkspaceTarget(resolve: { () -> WorkspaceModel? in
            let store = AppDomainRuntimeComposition.shared.runtime.workspaceStore
            guard let snapshot = await store.canonicalWorkspaceSnapshot(id), snapshot.health.acceptsMutations,
                  let workspace = try? WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                      documentBytes: snapshot.document.documentBytes, fileURL: snapshot.document.fileURL
                  ), workspace.id == id, !workspace.isEphemeral, workspace.consolidatedIntoWorkspaceID == nil,
                  !self.windowStatesManager.isTerminating, !Task.isCancelled else { return nil }
            return workspace
        }, matchingWindow: matchingWindow, waitForRestore: {
            await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id)
        }, open: { (workspace: WorkspaceModel) -> WindowState? in
            guard !windowStatesManager.isTerminating, let opened = try? await windowStatesManager.openNewMainWindow(
                matchingRestoreWorkspaceID: id
            ) else { return nil }
            var claimed = false
            defer { if !claimed { opened.discardUnusedNavigationWindow() } }
            await opened.awaitWorkspaceRoutingReadiness()
            await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: id, openedWindowID: opened.windowID)
            guard !windowStatesManager.isTerminating, !Task.isCancelled, !opened.isClosing,
                  windowStatesManager.allWindows.contains(where: { $0 === opened }) else { return nil }
            if let existing = matchingWindow() {
                claimed = existing === opened
                return existing
            }
            if !isShowing(opened) {
                if opened.workspaceManager.activeWorkspace != nil {
                    return nil
                }
                guard await (opened.workspaceManager.requestWorkspaceSwitch(
                    to: workspace, saveState: true, reason: "workspaceDeepLink", silent: true
                )).didSwitch else { return nil }
            }
            claimed = true
            return opened
        }, show: { target in
            guard isShowing(target), !windowStatesManager.isTerminating, !Task.isCancelled else { return }
            if let tabID = route.tabID {
                _ = await target.navigateAgentDeepLinkTab(tabID, sessionID: route.sessionID, workspaceID: id, workspaceLink: true)
            }
            guard isShowing(target), windowStatesManager.allWindows.contains(where: { $0 === target }),
                  !windowStatesManager.isTerminating, !Task.isCancelled else { return }
            if MCPBackgroundModeCoordinator.shared.backgroundedWindowID == target.windowID {
                MCPBackgroundModeCoordinator.shared.restore()
                return
            }
            if target.nsWindow?.isMiniaturized == true { target.nsWindow?.deminiaturize(nil) }
            target.focusWindowIfPossible()
        })
    }

    static func preferredWorkspaceWindow<Window>(
        _ windows: [Window], rank: (Window) -> (Int, Int, Int)?
    ) -> Window? {
        var best: (Window, (Int, Int, Int))?
        for window in windows {
            guard let score = rank(window), best.map({ score < $0.1 }) ?? true else { continue }
            best = (window, score)
        }
        return best?.0
    }

    static func routeWorkspaceTarget<Workspace, Window>(
        resolve: () async -> Workspace?, matchingWindow: () -> Window?,
        waitForRestore: () async -> Bool = { false },
        open: (Workspace) async -> Window?, show: (Window) async -> Void
    ) async {
        guard let workspace = await resolve(), !Task.isCancelled else { return }
        var existing = matchingWindow()
        if existing == nil, await waitForRestore() {
            existing = matchingWindow()
        }
        guard !Task.isCancelled else { return }
        if let existing {
            await show(existing)
        } else if let opened = await open(workspace), !Task.isCancelled {
            await show(opened)
        }
    }

    @discardableResult
    private func routeAgentSession(
        _ route: AgentSessionDeepLinkRoute, sourceURL: URL?, canReadRunningTranscript: Bool = false
    ) async -> AgentSessionRouteResult {
        guard await windowStatesManager.workspaceNavigation.begin(route.workspaceID) else { return .workspaceUnavailable }
        defer { windowStatesManager.workspaceNavigation.end(route.workspaceID) }
        let liveWindows = windowStatesManager.allWindows.filter { !$0.isClosing }
        guard !liveWindows.isEmpty else {
            if let sourceURL {
                windowStatesManager.pendingURLs.append(sourceURL)
                NSApp?.activate(ignoringOtherApps: true)
            }
            return .workspaceUnavailable
        }
        // Cold-launch URLs may drain as soon as a window registers.
        for window in liveWindows where !window.isClosing && !window.workspaceManager.isInitialized {
            guard !Task.isCancelled, !windowStatesManager.isTerminating else { return .workspaceUnavailable }
            await window.workspaceManager.awaitInitialized()
        }
        await windowStatesManager.waitForWindowRestoreBeforeWorkspaceLink(workspaceID: route.workspaceID)
        await windowStatesManager.awaitInitialCatalogForWorkspaceRoutingIfNeeded(workspaceID: route.workspaceID)
        guard !windowStatesManager.isTerminating, !Task.isCancelled else { return .workspaceUnavailable }
        return await Self.routeAgentSessionTarget(route, candidates: { () -> [AgentSessionCandidate<WindowState>] in
            guard !self.windowStatesManager.isTerminating else { return [] }
            let windows = self.windowStatesManager.allWindows.filter { !$0.isClosing }
            // A notification's window is a hint. Resolve the exact live binding
            // before focusing or switching anything, including after a catalog await.
            if let sessionID = route.sessionID {
                let evidence = AgentSessionCarrierResolver.capture(
                    windows: windows, sessionIDs: [sessionID], includeRuntimeOwners: true
                )
                guard evidence.agrees(sessionID: sessionID, workspaceID: route.workspaceID) else { return [] }
                if let owner = evidence.presenter(
                    sessionID: sessionID, workspaceID: route.workspaceID, tabID: route.tabID
                ) {
                    let window = owner.location.window
                    let manager = window.workspaceManager
                    guard manager.isInitialized, !manager.isSwitchingWorkspace, manager.activeWorkspaceSwitch == nil,
                          !window.hasUnfinishedRestoreExecution, let workspace = manager.activeWorkspace
                    else { return [.unready] }
                    return [.showing(window, workspace)]
                }
            }
            let preferred = windows.first { $0.windowID == route.windowID }
            let ordered = preferred.map { [$0] } ?? []
            return (ordered + windows.filter { $0 !== preferred }).compactMap { window in
                let manager = window.workspaceManager
                let showingTarget = manager.activeWorkspaceID == route.workspaceID
                guard manager.isInitialized, !manager.isSwitchingWorkspace, manager.activeWorkspaceSwitch == nil,
                      !window.hasUnfinishedRestoreExecution
                else { return showingTarget ? .unready : nil }
                if showingTarget {
                    guard let workspace = manager.activeWorkspace, workspace.id == route.workspaceID else { return .unready }
                    return .showing(window, workspace)
                }
                guard let workspace = manager.workspace(withID: route.workspaceID) else { return nil }
                return .canSwitch(window, localEphemeralWorkspace: workspace.isEphemeral ? workspace : nil)
            }
        }, resolveWorkspace: {
            let store = AppDomainRuntimeComposition.shared.runtime.workspaceStore
            guard let snapshot = await store.canonicalWorkspaceSnapshot(route.workspaceID), snapshot.health.acceptsMutations else { return nil }
            return try? WorkspaceManagerViewModel.decodeDomainWorkspaceProjection(
                documentBytes: snapshot.document.documentBytes,
                fileURL: snapshot.document.fileURL,
                preserveUnreadableDocument: false
            )
        }, navigate: { window, workspace in
            await window.routeToAgentSession(route, validatedWorkspace: workspace, canReadRunningTranscript: canReadRunningTranscript)
        })
    }

    enum AgentSessionCandidate<Window> {
        case showing(Window, WorkspaceModel)
        case canSwitch(Window, localEphemeralWorkspace: WorkspaceModel? = nil)
        case unready
    }

    static func containsAgentDeepLinkTab(_ tabID: UUID, in workspace: WorkspaceModel) -> Bool {
        workspace.composeTabs.contains { $0.id == tabID } || workspace.stashedTabs.contains { $0.tab.id == tabID }
    }

    static func routeAgentSessionTarget<Window>(
        _ route: AgentSessionDeepLinkRoute,
        candidates: () -> [AgentSessionCandidate<Window>],
        resolveWorkspace: () async -> WorkspaceModel?,
        navigate: (Window, WorkspaceModel) async -> AgentSessionRouteResult
    ) async -> AgentSessionRouteResult {
        var snapshot = candidates()
        var readWorkspace = false
        var workspace: WorkspaceModel?
        while !Task.isCancelled {
            var hasActiveCopy = false
            var hasUnreadyCopy = false
            var switchTarget: (window: Window, localEphemeralWorkspace: WorkspaceModel?)?
            for candidate in snapshot {
                switch candidate {
                case let .showing(window, activeWorkspace):
                    hasActiveCopy = true
                    if activeWorkspace.composeTabsDecodeWasLossy {
                        hasUnreadyCopy = true
                    } else if containsAgentDeepLinkTab(route.tabID, in: activeWorkspace) {
                        return await navigate(window, activeWorkspace)
                    }
                case let .canSwitch(window, localEphemeralWorkspace):
                    if switchTarget == nil { switchTarget = (window, localEphemeralWorkspace) }
                case .unready:
                    hasUnreadyCopy = true
                }
            }
            if hasUnreadyCopy { return .workspaceUnavailable }
            if hasActiveCopy { return .tabUnavailable }
            guard let switchTarget else { return .workspaceUnavailable }
            let destination = switchTarget.localEphemeralWorkspace ?? workspace
            if switchTarget.localEphemeralWorkspace != nil || readWorkspace {
                guard let destination, destination.id == route.workspaceID,
                      !destination.composeTabsDecodeWasLossy else { return .workspaceUnavailable }
                guard containsAgentDeepLinkTab(route.tabID, in: destination) else { return .tabUnavailable }
                return await navigate(switchTarget.window, destination)
            }
            workspace = await resolveWorkspace()
            readWorkspace = true
            snapshot = candidates()
        }
        return .workspaceUnavailable
    }

    nonisolated static func legacyWindowPreference(for url: URL) -> LegacyWindowPreference {
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           components.host?.lowercased() == "prompt"
        {
            return .earliest
        }
        return .latest
    }

    enum LegacyWindowPreference: Equatable {
        case earliest
        case latest
    }
}
