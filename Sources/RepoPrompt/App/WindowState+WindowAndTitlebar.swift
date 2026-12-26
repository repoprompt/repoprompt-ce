import AppKit
import Combine
import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

extension WindowState {
    // MARK: - Window Management

    /// Attaches the NSWindow to this state and updates the title.
    /// Uses deferred title update to avoid triggering layout during window lifecycle events
    /// (REPOPROMPT-1K4 fix).
    func attachWindow(_ window: NSWindow?) {
        performWindowAttachment(window, update: updateAttachedWindow)
    }

    /// The admission boundary is window-independent so a deferred attach can be tested without
    /// opening an AppKit window. Detach must still clean up after closing has begun.
    func performWindowAttachment<Window>(_ window: Window?, update: (Window?) -> Void) {
        // WindowAccessor may deliver its deferred callback after the idempotent beginClose ran.
        guard window == nil || !isClosing else { return }
        update(window)
    }

    /// Only the exact request which provisioned an empty navigation window can
    /// discard it. An explicit New Window or a claimed restore slot never qualifies.
    func discardUnusedNavigationWindow() {
        guard case let .mcp(requestID) = openIntent else { return }
        unusedNavigationRequest = requestID
        finishNavigationCleanup()
    }

    func finishNavigationCleanup() {
        if takeNavigationCloseIfReady(attached: nsWindow != nil) { requestClose() }
    }

    func takeNavigationCloseIfReady(attached: Bool) -> Bool {
        guard let request = unusedNavigationRequest else { return false }
        guard openIntent == .mcp(requestID: request), !isClosing,
              !restoreLifetime.hasAcceptedRestore, !workspaceManager.isSwitchingWorkspace,
              workspaceManager.activeWorkspaceSwitch == nil, workspaceManager.activeWorkspaceID == nil,
              commandQueue.isEmpty, !isProcessingCommandQueue, pendingRestorePlacement == nil,
              nsWindow?.attachedSheet == nil
        else {
            unusedNavigationRequest = nil
            return false
        }
        guard attached else { return false }
        unusedNavigationRequest = nil
        return true
    }

    func updateAttachedWindow(_ window: NSWindow?) {
        defer { windowStatesManager?.scheduleMCPApprovalHostUpdate() }
        // Detach path (always do the cleanup even if both are nil)
        if window == nil {
            let oldWindow = nsWindow
            detachTitlebarAccessoryControllers(from: oldWindow)
            nsWindow = nil
            removeFocusObservers()
            removePresentationVisibilityObservers()
            pendingWindowTitleUpdateTask?.cancel()
            pendingWindowTitleUpdateTask = nil
            pendingFocusUpdateTask?.cancel()
            pendingFocusUpdateTask = nil
            scheduleFocusUpdate(from: nil)
            schedulePresentationVisibilityUpdate(from: nil)
            return
        }
        guard let window else { return }

        if nsWindow === window {
            configureWindowChrome(for: window)
            ensureWindowDelegateProxy(for: window)
            scheduleFocusUpdate(from: window)
            schedulePresentationVisibilityUpdate(from: window)
            requestWindowTitleUpdate(reason: .windowAttached)
            applyAgentTitlebarAccessoryIfPossible()
            return
        }

        if let oldWindow = nsWindow, oldWindow !== window {
            detachTitlebarAccessoryControllers(from: oldWindow)
        }
        nsWindow = window
        if AppLaunchConfiguration.current.isUITestSession {
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
        }
        configureWindowChrome(for: window)
        applyPendingRestorePlacementIfPossible()
        windowStatesManager?.reconcilePendingTabAttachments()
        installFocusObservers(for: window)
        scheduleFocusUpdate(from: window)
        installPresentationVisibilityObservers(for: window)
        schedulePresentationVisibilityUpdate(from: window)
        ensureWindowDelegateProxy(for: window)
        // Use deferred update to avoid recursive layout issues
        requestWindowTitleUpdate(reason: .windowAttached)
        // Install Agent mode titlebar accessory if requested before window was attached
        applyAgentTitlebarAccessoryIfPossible()
        if unusedNavigationRequest != nil {
            Task { @MainActor [weak self] in self?.finishNavigationCleanup() }
        }
        StartupPhaseLog.mark(.windowAttached, window: windowID)
    }

    func configureWindowChrome(for window: NSWindow) {
        // RepoPrompt's own window session is the single source of truth for launch restoration.
        window.isRestorable = false
        // Give independently created SwiftUI scenes one explicit main-window tabbing group so
        // AppKit keeps Merge All Windows available from whichever main window is active.
        window.tabbingIdentifier = Self.mainWindowTabbingIdentifier
        window.tabbingMode = .automatic

        // Keep titlebar visually continuous with content (no horizontal separator).
        window.toolbar?.showsBaselineSeparator = false
        if #unavailable(macOS 15.0) {
            window.titleVisibility = .hidden
        }
        // SwiftUI can recreate toolbar chrome during toolbar updates; re-apply on next runloop.
        DispatchQueue.main.async { [weak window] in
            window?.toolbar?.showsBaselineSeparator = false
            if #unavailable(macOS 15.0) {
                window?.titleVisibility = .hidden
            }
        }
    }

    private var sessionWindow: NSWindow? {
        nsWindow?.tabGroup?.selectedWindow ?? nsWindow
    }

    var frameDescriptor: String? {
        if let frame = pendingRestorePlacement?.frame { return NSStringFromRect(frame) }
        return sessionWindow.map { NSStringFromRect($0.frame) }
    }

    var sessionMiniaturized: Bool? {
        pendingRestorePlacement?.isMiniaturized ?? sessionWindow?.isMiniaturized
    }

    var tabGroupPosition: (group: ObjectIdentifier, index: Int, selected: Bool)? {
        guard let window = nsWindow,
              let group = window.tabGroup,
              group.windows.count > 1,
              let index = group.windows.firstIndex(of: window)
        else { return nil }
        return (ObjectIdentifier(group), index, group.selectedWindow === window)
    }

    func applyRestorePlacement(_ placement: WindowRestorePlacementPlanner.Placement) {
        restoredTabOrderIndex = placement.tabOrderIndex
        pendingRestorePlacement = placement
        applyPendingRestorePlacementIfPossible()
    }

    func applyPendingRestorePlacementIfPossible() {
        guard !isClosing, let placement = pendingRestorePlacement, let window = nsWindow else { return }
        let manager = windowStatesManager ?? WindowStatesManager.shared
        if let hostID = placement.tabHostWindowID {
            if let hostState = manager.window(withID: hostID), !hostState.isClosing {
                guard let hostWindow = hostState.nsWindow else {
                    // Host is registered but its NSWindow has not attached yet; wait for reconcile.
                    return
                }
                if hostWindow !== window, let group = hostWindow.tabGroup {
                    pendingRestorePlacement = nil
                    guard !group.windows.contains(window) else { return }
                    let selected = group.selectedWindow ?? hostWindow
                    let index = group.windows.firstIndex { tab in
                        guard let order = manager.allWindows.first(where: { $0.nsWindow === tab })?.restoredTabOrderIndex,
                              let childOrder = restoredTabOrderIndex else { return false }
                        return order > childOrder
                    } ?? group.windows.count
                    RestoredWorkspaceWindow.placeInBackground(window, asTab: true) {
                        group.insertWindow(window, at: index)
                        if case .restore = openIntent, group.selectedWindow !== selected, group.windows.contains(selected) {
                            group.selectedWindow = selected
                        }
                    }
                    return
                }
            }
            // A closed host leaves this window with its own saved placement.
        }
        if let frame = placement.frame {
            window.setFrame(frame, display: window.isVisible)
        }
        pendingRestorePlacement = nil
        let app = NSApplication.shared
        let canPresent = app.isActive && app.keyWindow == nil && app.mainWindow == nil && manager.allWindows.count == 1
        let presentation = placement.presentation(for: openIntent, canPresentInitialWindow: canPresent)
        switch presentation {
        case .unchanged: break
        case .initial: window.makeKeyAndOrderFront(nil)
        case .background, .miniaturized:
            RestoredWorkspaceWindow.placeInBackground(window, asTab: false) {
                if !window.isVisible { window.orderBack(nil) }
                if presentation == .miniaturized { window.miniaturize(nil) }
            }
        }
    }

    func ensureWindowDelegateProxy(for window: NSWindow) {
        if let proxy = windowDelegateProxy {
            if window.delegate !== proxy {
                proxy.forwardedDelegate = window.delegate
                window.delegate = proxy
            }
        } else {
            let proxy = InterceptingWindowDelegateProxy(windowState: self, forwardedDelegate: window.delegate)
            windowDelegateProxy = proxy
            window.delegate = proxy
        }
    }

    func installFocusObservers(for window: NSWindow) {
        guard focusObservedWindow !== window else { return }
        removeFocusObservers()
        focusObservedWindow = window

        let nc = NotificationCenter.default

        let changes = [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification
        ]
        Publishers.MergeMany(changes.map { nc.publisher(for: $0, object: window) })
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !isClosing else { return }
                windowStatesManager?.persistWindowSession(reason: "windowPlacement")
            }
            .store(in: &focusCancellables)

        Publishers.MergeMany(
            nc.publisher(for: NSWindow.didBecomeKeyNotification, object: window),
            nc.publisher(for: NSWindow.didResignKeyNotification, object: window),
            nc.publisher(for: NSApplication.didBecomeActiveNotification),
            nc.publisher(for: NSApplication.didResignActiveNotification)
        )
        .receive(on: RunLoop.main)
        .sink { [weak self, weak window] notification in
            guard let self, let window, nsWindow === window, !isClosing else { return }
            scheduleFocusUpdate(from: window)
            let coordinator = (windowStatesManager ?? WindowStatesManager.shared).activationCoordinator
            coordinator.handleWorkspaceFocusChange(notification.name, for: self, window: window)
        }
        .store(in: &focusCancellables)
    }

    func removeFocusObservers() {
        (windowStatesManager ?? WindowStatesManager.shared).activationCoordinator.cancelWorkspaceOpeningAvailabilityRefresh(for: windowID)
        focusCancellables.removeAll()
        focusObservedWindow = nil
    }

    func installPresentationVisibilityObservers(for window: NSWindow) {
        guard !isClosing, presentationVisibilityObservedWindow !== window else { return }
        removePresentationVisibilityObservers()
        presentationVisibilityObservedWindow = window

        let nc = NotificationCenter.default
        let publishers = WindowPresentationVisibility.windowNotifications.map {
            nc.publisher(for: $0, object: window)
        } + WindowPresentationVisibility.applicationNotifications.map {
            nc.publisher(for: $0)
        }
        for publisher in publishers {
            publisher
                .receive(on: RunLoop.main)
                .sink { [weak self, weak window] _ in
                    guard let self, let window else { return }
                    schedulePresentationVisibilityUpdate(from: window)
                }
                .store(in: &presentationVisibilityCancellables)
        }
    }

    func removePresentationVisibilityObservers() {
        presentationVisibilityCancellables.removeAll()
        presentationVisibilityObservedWindow = nil
    }

    /// Samples after a yield so a notification delivered mid-update never publishes in place, and
    /// only for the window still attached; `nil` (detached) restores the unknown-is-visible default.
    func schedulePresentationVisibilityUpdate(from window: NSWindow?) {
        guard !shouldSuppressObservationSideEffects else { return }
        pendingPresentationVisibilityTask?.cancel()
        pendingPresentationVisibilityTask = Task { [weak self, weak window] in
            guard let self else { return }
            await Task.yield()
            guard !Task.isCancelled, !shouldSuppressObservationSideEffects else { return }
            let visible: Bool
            if let window {
                guard nsWindow === window else { return }
                visible = WindowPresentationVisibility.sample(window)
            } else {
                guard nsWindow == nil else { return }
                visible = true
            }
            guard isPresentationVisible != visible else { return }
            chromePresentation.isPresentationVisible = visible
        }
    }

    func setFocused(_ focused: Bool) {
        guard !shouldSuppressObservationSideEffects else { return }
        guard isCurrentlyFocused != focused else { return }
        isCurrentlyFocused = focused
        directCLIFocusRefresh.handleFocusChange(
            focused,
            isStillEligible: { [weak self] in
                guard let self else { return false }
                return !shouldSuppressObservationSideEffects && isCurrentlyFocused
            },
            refresh: { [weak apiSettingsViewModel] forceDevinRefresh in
                await apiSettingsViewModel?.refreshDirectCLIProviderConnectionState(forceDevinRefresh: forceDevinRefresh)
            }
        )
        NotificationService.shared.agentNotifications.visibilityMayHaveChanged()
        workspaceFilesViewModel.setWindowFocused(focused)
        scheduleFocusSideEffects(focused)
    }

    func scheduleFocusUpdate(from window: NSWindow?) {
        guard !shouldSuppressObservationSideEffects else { return }
        pendingFocusUpdateTask?.cancel()
        pendingFocusUpdateTask = Task { [weak self, weak window] in
            await Task.yield()
            guard !Task.isCancelled, let self, nsWindow === window, !shouldSuppressObservationSideEffects else { return }
            // A transient key event during tab insertion must not become durable focus.
            applyFocus(window?.isKeyWindow == true && NSApplication.shared.isActive)
        }
    }

    func scheduleFocusSideEffects(_ focused: Bool) {
        guard !shouldSuppressObservationSideEffects else { return }
        pendingFocusSideEffectsTask?.cancel()
        pendingFocusSideEffectsTask = Task { [weak self] in
            guard let self else { return }
            await Task.yield()
            guard !Task.isCancelled, !shouldSuppressObservationSideEffects, isCurrentlyFocused == focused else { return }
            if focused, nsWindow?.isKeyWindow != true || !NSApplication.shared.isActive { return }
            onFocusChanged?(focused)
        }
    }

    @MainActor
    func applyFocus(_ focused: Bool) {
        setFocused(focused)
    }

    /// Safe to call from WindowAccessor notifications; doesn't mutate SwiftUI state.
    func reassertWindowTitle() {
        guard !shouldSuppressObservationSideEffects else { return }
        applyCoherentWindowTitle()
    }

    /// Installs one complete resolution and reasserts the same string to SwiftUI and AppKit.
    @MainActor
    func applyCoherentWindowTitle() {
        coherentTitlePresentation = resolveCoherentTitlePresentation()
        let title = coherentTitlePresentation.renderedTitle
        if displayedWindowTitle != title {
            chromePresentation.displayedWindowTitle = title
        }
        refreshAgentChatTitleCluster()
        guard let window = nsWindow else { return }
        if window.title == title, lastAppliedWindowTitle == title {
            return
        }
        window.title = title
        lastAppliedWindowTitle = title
    }

    func makeCloseImpactSnapshot() -> WindowCloseImpactSnapshot {
        let manager = windowStatesManager ?? WindowStatesManager.shared
        let allWindows = manager.allWindows
        let mcpEnabledWindowIDs = Set(manager.mcpEnabledWindowIDs())
        let activityItems = workspaceManager.activeSessionSnapshot().items.map {
            WindowCloseActivityItem(
                id: $0.id,
                count: $0.count,
                singularLabel: $0.singularLabel,
                pluralLabel: $0.pluralLabel
            )
        }

        return WindowCloseImpactSnapshot(
            isTerminating: manager.isTerminating,
            isLastAppWindow: allWindows.count == 1 && allWindows.first === self,
            isLastMCPEnabledWindow: mcpEnabledWindowIDs.count == 1 && mcpEnabledWindowIDs.contains(windowID),
            activeItems: activityItems,
            mcp: mcpServer.currentCloseSafetyState
        )
    }

    @discardableResult
    func closeActiveComposeTabFromShortcut() -> Task<Void, Never>? {
        guard let activeTabID = promptManager.activeComposeTabID,
              promptManager.canCloseActiveComposeTab
        else {
            return nil
        }

        return Task {
            await AgentSessionDeletionOrigin.currentTaskLocal.withValue(.userUI) {
                _ = await promptManager.stashTab(activeTabID)
            }
        }
    }

    /// Starts a new Agent session tab (mirrors the titlebar "New Session" control).
    func startNewAgentSessionFromGlobalShortcut() {
        guard workspaceManager.activeWorkspace != nil else { return }

        Task {
            let activeTabID = await MainActor.run { agentModeViewModel.currentTabID }
            if await MainActor.run(body: { agentModeViewModel.shouldSwallowNewSessionClick(for: activeTabID) }) {
                return
            }
            await agentModeViewModel.openNewAgentComposer()
        }
    }

    /// Stops the current session's active run through the same guarded target as the composer
    /// Stop button. Returns `false` when there is nothing to stop.
    @discardableResult
    func stopAgentRunFromShortcut() -> Bool {
        let viewModel = agentModeViewModel
        guard viewModel.isAgentModeActive else { return false }
        if let target = viewModel.composerRunCancelTarget(tabID: viewModel.currentTabID) {
            Task { _ = await viewModel.cancelAgentRun(target: target) }
            return true
        }
        guard let target = viewModel.composerOracleBackgroundCancelTarget(tabID: viewModel.currentTabID) else { return false }
        Task { _ = await viewModel.cancelOracleBackground(target: target) }
        return true
    }

    /// Moves focus to the current session's composer. Ending the current field's editing first
    /// matches clicking into the composer; the composer still validates its tab and window.
    func focusAgentComposerFromShortcut() {
        let viewModel = agentModeViewModel
        guard viewModel.isAgentModeActive, let tabID = viewModel.currentTabID, let nsWindow else { return }
        if nsWindow.firstResponder !== nsWindow { nsWindow.makeFirstResponder(nil) }
        viewModel.repromptUIStore.requestComposerFocus(tabID: tabID)
    }

    /// Restores the most recently stashed session, like reopening the last closed tab.
    func reopenLastStashedAgentSessionFromShortcut() {
        guard let workspace = workspaceManager.activeWorkspace,
              agentModeViewModel.canPerformDirectSidebarCommand(workspaceID: workspace.id),
              let stashed = workspace.stashedTabs.max(by: { $0.stashedAt < $1.stashedAt })
        else { return }
        Task { await promptManager.unstashTab(stashed.id) }
    }

    /// Switches to the next session in sidebar order with an unseen attention badge.
    func focusNextAttentionAgentSessionFromShortcut() {
        guard workspaceManager.activeWorkspace != nil,
              let tabID = agentModeViewModel.nextAttentionSidebarSessionTabID(
                  from: promptManager.activeComposeTabID,
                  in: promptManager.currentComposeTabs
              )
        else { return }
        Task { await promptManager.switchComposeTab(tabID) }
    }

    func requestClose(authorization: WindowCloseAuthorization? = nil) {
        // A vetoed deletion close must not turn a subsequent ordinary close into retirement.
        let wasRequestingDeletionClose = isRequestingWorkspaceDeletionClose
        isRequestingWorkspaceDeletionClose = wasRequestingDeletionClose || authorization?.source == .workspaceDelete
        defer { isRequestingWorkspaceDeletionClose = wasRequestingDeletionClose }
        if let authorization {
            closeCoordinator.enqueueAuthorization(authorization)
        }
        nsWindow?.performClose(nil)
    }

    // MARK: - Agent Mode Titlebar Accessory

    @discardableResult
    func removeTitlebarAccessory(
        _ accessory: NSTitlebarAccessoryViewController?,
        from window: NSWindow? = nil
    ) -> Bool {
        guard let accessory, let window = window ?? nsWindow else { return false }
        let indexes = window.titlebarAccessoryViewControllers.enumerated().compactMap { index, candidate in
            candidate === accessory ? index : nil
        }
        guard !indexes.isEmpty else { return false }

        for index in indexes.sorted(by: >) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        configureWindowChrome(for: window)
        return true
    }

    func detachTitlebarAccessoryControllers(from window: NSWindow?) {
        let accessories: [NSTitlebarAccessoryViewController] = [
            agentTitlebarAccessory as NSTitlebarAccessoryViewController?
        ].compactMap(\.self)

        if let window, !accessories.isEmpty {
            let accessoryIDs = Set(accessories.map { ObjectIdentifier($0) })
            let indexes = window.titlebarAccessoryViewControllers.enumerated().compactMap { index, candidate in
                accessoryIDs.contains(ObjectIdentifier(candidate)) ? index : nil
            }

            for index in indexes.sorted(by: >) {
                window.removeTitlebarAccessoryViewController(at: index)
            }
            if !indexes.isEmpty {
                configureWindowChrome(for: window)
            }
        }

        agentTitlebarAccessory = nil
    }

    func clearTitlebarAccessoryRequestsForClose() {
        wantsAgentTitlebarAccessory = false
        agentNewSessionAction = nil
    }

    func currentAgentTitlebarChatOptionsTarget() -> AgentChatOptionsMenuTarget? {
        guard wantsAgentTitlebarAccessory,
              let workspace = workspaceManager.activeWorkspace,
              let tabID = promptManager.activeComposeTabID,
              agentModeViewModel.currentTabID == tabID,
              let tab = workspace.composeTabs.first(where: { $0.id == tabID }),
              titlePresentationAdmits(workspaceID: workspace.id, tabID: tabID)
        else {
            return nil
        }
        let agentSessionID = agentModeViewModel.explicitActiveSessionID(for: tabID)
        guard agentSessionID != nil || agentModeViewModel.isUnsentForegroundDraft(tabID: tabID) else {
            return nil
        }
        return AgentChatOptionsMenuTarget(
            windowID: windowID,
            workspaceID: workspace.id,
            tabID: tabID,
            agentSessionID: agentSessionID,
            tabName: tab.name
        )
    }

    func agentChatTitleClusterMenuTargetIsValid(_ target: AgentChatOptionsMenuTarget) -> Bool {
        guard target.windowID == windowID,
              let workspace = workspaceManager.activeWorkspace,
              workspace.id == target.workspaceID,
              let tab = workspace.composeTabs.first(where: { $0.id == target.tabID }),
              titlePresentationAdmits(workspaceID: target.workspaceID, tabID: target.tabID),
              tab.name == target.tabName
        else {
            return false
        }
        guard agentModeViewModel.explicitActiveSessionID(for: target.tabID) == target.agentSessionID else {
            return false
        }
        if target.agentSessionID == nil {
            return agentModeViewModel.isUnsentForegroundDraft(tabID: target.tabID)
        }
        return true
    }

    func agentChatTitleClusterMenuSnapshot() -> AgentChatOptionsMenuSnapshot? {
        guard let target = currentAgentTitlebarChatOptionsTarget(),
              agentChatTitleClusterMenuTargetIsValid(target),
              let tab = workspaceManager.activeWorkspace?.composeTabs.first(where: { $0.id == target.tabID })
        else {
            refreshAgentChatTitleCluster()
            return nil
        }
        let copySessionIDTarget = target.agentSessionID.flatMap { sessionID in
            agentModeViewModel.agentSessionCopyIDTarget(
                tabID: target.tabID,
                sessionID: sessionID,
                tabName: tab.name
            )
        }
        return AgentChatOptionsMenuSnapshot(
            target: target,
            isPinned: tab.isPinned,
            copySessionIDTarget: copySessionIDTarget
        )
    }

    /// Keyboard actions reuse the titlebar's captured, revalidated targets and confirmation UI.
    func performAgentChatShortcut(_ action: AgentChatShortcutAction) {
        guard !isClosing,
              NSApplication.shared.modalWindow == nil,
              nsWindow?.attachedSheet == nil,
              let snapshot = agentChatTitleClusterMenuSnapshot()
        else { return }
        action.perform(snapshot: snapshot, actions: agentChatTitleClusterMenuActions())
    }

    func agentChatTitleClusterMenuActions(
        handoffInstructionsProvider: @escaping AgentSessionHandoffInstructionsProvider = {
            GlobalSettingsStore.shared.agentSessionHandoffInstructions()
        },
        handoffOversizedFeedback: ((Int, Int) -> Void)? = nil,
        copyToClipboard: @escaping (String) -> Void = { value in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(value, forType: .string)
        }
    ) -> AgentChatOptionsMenuActions {
        AgentChatOptionsMenuActions(
            togglePin: { [weak self] target in self?.toggleAgentChatPinFromTitlebar(target: target) },
            rename: { [weak self] target in self?.renameAgentChatFromTitlebar(target: target) },
            stash: { [weak self] target in self?.stashAgentChatFromTitlebar(target: target) },
            copyHandoffPrompt: { [weak self] target in
                self?.copyAgentChatHandoffPromptFromTitlebar(
                    target: target,
                    handoffInstructionsProvider: handoffInstructionsProvider,
                    handoffOversizedFeedback: handoffOversizedFeedback,
                    copyToClipboard: copyToClipboard
                )
            },
            copySessionID: { [weak self] target in self?.copyAgentSessionIDFromTitlebar(target: target, copyToClipboard: copyToClipboard) },
            delete: { [weak self] target in self?.confirmDeleteAgentChatFromTitlebar(target: target) },
            windowColorMenu: { [weak self] workspaceID in
                guard let self, workspaceAccent.state.workspaceID == workspaceID,
                      let select = workspaceAccent.menuAction
                else { return nil }
                return .init(current: workspaceAccent.state.color, select: select)
            },
            reconnect: { [weak self] target in
                guard let self, let sessionID = target.agentSessionID else { return nil }
                return AgentReconnectAction.resolve(in: agentModeViewModel, tabID: target.tabID, sessionID: sessionID, workspaceID: target.workspaceID) { [weak self] in
                    self?.agentChatTitleClusterMenuTargetIsValid(target) == true
                }
            }
        )
    }

    /// Titlebar Copy Session ID.
    ///
    /// Revalidates the generation-bearing capture immediately before writing. A stale capture writes
    /// nothing to the clipboard and shows no confirmation, so the user is never told a copy happened
    /// for a session that already rebound or closed.
    @discardableResult
    func copyAgentSessionIDFromTitlebar(
        target: AgentSessionCopyIDTarget,
        copyToClipboard: (String) -> Void = { value in
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(value, forType: .string)
        }
    ) -> Bool {
        guard !isClosing,
              target.windowID == windowID,
              titlePresentationAdmits(workspaceID: target.workspaceID, tabID: target.tabID)
        else { return false }
        let copied = agentModeViewModel.copyAgentSessionID(
            target: target,
            isWindowClosing: isClosing,
            copyToClipboard: copyToClipboard
        )
        guard copied else { return false }
        agentChatTitleCluster.showCopiedNotice("Session ID copied")
        return true
    }

    func refreshAgentChatTitleCluster() {
        agentChatTitleCluster.update(
            title: displayedWindowTitle,
            showsChatOptions: currentAgentTitlebarChatOptionsTarget() != nil
        )
        let workspaceID = titleColorableWorkspace()?.id
        workspaceAccent.update(
            workspaceID: workspaceID,
            color: coherentTitlePresentation.workspaceColor,
            activation: workspaceManager.workspaceColorMenuGeneration,
            menuAction: workspaceID.flatMap { titleWorkspaceColorAction(for: $0) }
        )
    }

    /// The workspace the installed title shows, when it can be coloured.
    func titleColorableWorkspace() -> WorkspaceModel? {
        workspaceManager.colorableWorkspace(withID: coherentTitlePresentation.workspaceID)
    }

    /// Apply a menu choice only while the title still represents the same workspace.
    private func titleWorkspaceColorAction(for workspaceID: UUID) -> ((WorkspaceColor?) -> Void)? {
        guard let select = workspaceManager.activeWorkspaceColorAction(for: workspaceID) else { return nil }
        return { [weak self] color in
            guard let self, !isClosing, coherentTitlePresentation.workspaceID == workspaceID else { return }
            select(color)
        }
    }

    func toggleAgentChatPinFromTitlebar(target: AgentChatOptionsMenuTarget) {
        guard agentChatTitleClusterMenuTargetIsValid(target) else { return }
        promptManager.toggleComposeTabPinned(target.tabID)
    }

    func copyAgentChatHandoffPromptFromTitlebar(
        target: AgentChatOptionsMenuTarget,
        handoffInstructionsProvider: AgentSessionHandoffInstructionsProvider,
        handoffOversizedFeedback: ((Int, Int) -> Void)?,
        copyToClipboard: (String) -> Void
    ) {
        guard !isClosing, agentChatTitleClusterMenuTargetIsValid(target) else { return }
        let instructions = handoffInstructionsProvider()
        let outcome = performAgentChatHandoffCopy(
            target: target,
            instructions: instructions,
            copyToClipboard: copyToClipboard
        )
        guard case let .instructionsTooLong(count, maximum) = outcome else { return }
        if let handoffOversizedFeedback {
            handoffOversizedFeedback(count, maximum)
        } else {
            presentAgentChatHandoffInstructionsTooLongFeedback(count: count, maximum: maximum)
        }
    }

    @discardableResult
    func performAgentChatHandoffCopy(
        target: AgentChatOptionsMenuTarget,
        instructions: String,
        copyToClipboard: (String) -> Void
    ) -> AgentChatHandoffCopyOutcome {
        guard !isClosing,
              let agentSessionID = target.agentSessionID,
              agentChatTitleClusterMenuTargetIsValid(target)
        else {
            return .staleTarget
        }
        switch AgentSessionHandoffInstructionsPolicy.validation(of: instructions) {
        case .valid:
            break
        case let .tooLong(count, maximum):
            return .instructionsTooLong(count: count, maximum: maximum)
        }

        let prompt = AgentSessionHandoffPrompt.render(
            target: target,
            agentSessionID: agentSessionID,
            cliCommandName: MCPFilesystemConstants.identity.pathCLICommandName,
            instructions: instructions
        )
        copyToClipboard(prompt)
        return .copied
    }

    func presentAgentChatHandoffInstructionsTooLongFeedback(count: Int, maximum: Int) {
        guard !isClosing, let window = nsWindow, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Handoff Instructions Too Long"
        alert.informativeText = "The saved default contains \(count) characters; the maximum is \(maximum). Shorten or clear it in Settings → Agent Mode → Handoff Instructions, then try again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    func stashAgentChatFromTitlebar(target: AgentChatOptionsMenuTarget) {
        guard target.agentSessionID != nil, agentChatTitleClusterMenuTargetIsValid(target) else { return }
        Task { @MainActor [weak self] in
            guard let self, agentChatTitleClusterMenuTargetIsValid(target) else { return }
            await promptManager.stashTab(
                target.tabID,
                isMutationContextCurrent: { [weak self] in
                    self?.agentChatTitleClusterMenuTargetIsValid(target) == true
                }
            )
        }
    }

    func renameAgentChatFromTitlebar(target: AgentChatOptionsMenuTarget) {
        guard agentChatTitleClusterMenuTargetIsValid(target) else { return }
        let currentName = target.tabName
        let alert = NSAlert()
        alert.messageText = "Rename chat"
        alert.informativeText = "Choose a new name for this chat."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(string: currentName)
        input.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        input.selectText(nil)
        alert.accessoryView = input

        let applyRename: (NSApplication.ModalResponse) -> Void = { [weak self, weak input] response in
            guard response == .alertFirstButtonReturn,
                  let self,
                  let input,
                  agentChatTitleClusterMenuTargetIsValid(target)
            else { return }
            let newName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newName.isEmpty, newName != currentName else { return }
            agentModeViewModel.renameSession(tabID: target.tabID, to: newName)
        }

        if let window = nsWindow {
            alert.beginSheetModal(for: window, completionHandler: applyRename)
        } else {
            applyRename(alert.runModal())
        }
    }

    func confirmDeleteAgentChatFromTitlebar(target: AgentChatOptionsMenuTarget) {
        guard agentChatTitleClusterMenuTargetIsValid(target) else { return }
        let alert = NSAlert()
        alert.messageText = "Delete chat?"
        alert.informativeText = "This permanently deletes “\(target.tabName)”."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")

        let applyDelete: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn,
                  let self,
                  agentChatTitleClusterMenuTargetIsValid(target)
            else { return }
            Task { @MainActor [weak self] in
                guard let self, agentChatTitleClusterMenuTargetIsValid(target) else { return }
                #if DEBUG
                    agentModeViewModel.debugBeginSidebarDeleteRequest(
                        tabID: target.tabID,
                        source: "WindowState.titlebarDelete",
                        reason: "titlebar_delete_confirmation"
                    )
                #endif
                await deleteAgentChatFromTitlebar(target: target)
            }
        }

        if let window = nsWindow {
            alert.beginSheetModal(for: window, completionHandler: applyDelete)
        } else {
            applyDelete(alert.runModal())
        }
    }

    /// Executes the confirmed titlebar Delete action, retaining its stale-target guard.
    func deleteAgentChatFromTitlebar(target: AgentChatOptionsMenuTarget) async {
        guard agentChatTitleClusterMenuTargetIsValid(target) else { return }
        await promptManager.closeComposeTab(
            target.tabID,
            deletionOrigin: .userUI,
            isMutationContextCurrent: { [weak self] in
                self?.agentChatTitleClusterMenuTargetIsValid(target) == true
            }
        )
    }

    /// Shows or hides the Agent mode New Session titlebar edge accessory.
    /// - Parameters:
    ///   - visible: Whether to show the accessory
    ///   - onNewSession: Action to call when button is tapped (required when visible is true)
    func setAgentTitlebarAccessoryVisible(_ visible: Bool, onNewSession: (() -> Void)? = nil) {
        if visible {
            guard !shouldSuppressObservationSideEffects else { return }
            wantsAgentTitlebarAccessory = true
            agentNewSessionAction = onNewSession
            refreshAgentChatTitleCluster()
            applyAgentTitlebarAccessoryIfPossible()
        } else {
            wantsAgentTitlebarAccessory = false
            agentNewSessionAction = nil
            removeAgentTitlebarAccessory()
            refreshAgentChatTitleCluster()
        }
    }

    /// Tells the accessory the sidebar was hidden or shown: compose moves into it while hidden.
    func setAgentSidebarCollapsed(_ collapsed: Bool) {
        guard isAgentSidebarCollapsed != collapsed else { return }
        isAgentSidebarCollapsed = collapsed
        applyAgentTitlebarAccessoryIfPossible()
    }

    /// Installs the titlebar accessory if conditions are met (Agent mode active + window attached)
    func applyAgentTitlebarAccessoryIfPossible() {
        guard !shouldSuppressObservationSideEffects,
              wantsAgentTitlebarAccessory,
              let window = nsWindow,
              let action = agentNewSessionAction
        else {
            return
        }

        let windowID = windowID
        let toggleSidebar = {
            NotificationCenter.default.post(
                name: .toggleRepoPromptNavigationSidebar,
                object: nil,
                userInfo: ["windowID": windowID]
            )
        }
        if let existing = agentTitlebarAccessory {
            existing.update(
                isSidebarCollapsed: isAgentSidebarCollapsed,
                onToggleSidebar: toggleSidebar,
                onNewSession: action
            )
            if !window.titlebarAccessoryViewControllers.contains(where: { $0 === existing }) {
                window.addTitlebarAccessoryViewController(existing)
            }
        } else {
            let accessory = AgentModeTitlebarAccessoryViewController(
                isSidebarCollapsed: isAgentSidebarCollapsed,
                onToggleSidebar: toggleSidebar,
                onNewSession: action
            )
            window.addTitlebarAccessoryViewController(accessory)
            agentTitlebarAccessory = accessory
        }
        configureWindowChrome(for: window)
        collapseRedundantSingleWindowTabBarIfNeeded(for: window)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            collapseRedundantSingleWindowTabBarIfNeeded(for: window)
        }
    }

    func collapseRedundantSingleWindowTabBarIfNeeded(for window: NSWindow) {
        guard let tabbedWindows = window.tabbedWindows,
              tabbedWindows.count == 1,
              window.tabGroup?.isTabBarVisible == true
        else {
            return
        }
        window.toggleTabBar(nil)
    }

    /// Removes the titlebar accessory from the window
    func removeAgentTitlebarAccessory() {
        let accessory = agentTitlebarAccessory
        removeTitlebarAccessory(accessory)
        agentTitlebarAccessory = nil
    }

    func requestWindowTitleUpdate(reason: WindowTitleUpdateReason = .unspecified) {
        _ = reason
        scheduleWindowTitleUpdate()
    }

    /// Updates the window title to include the workspace name and instance number
    func updateWindowTitleIfPossible() {
        requestWindowTitleUpdate(reason: .explicit)
    }

    /// Only update the window title after a deferred hop to avoid recursive layout issues.
    func scheduleWindowTitleUpdate() {
        guard !shouldSuppressObservationSideEffects else { return }
        pendingWindowTitleUpdateTask?.cancel()
        pendingWindowTitleUpdateTask = Task { [weak self] in
            // Ensure this cannot run re-entrantly during a layout/constraints pass. Resolve `self`
            // only after the hop: a deferred title update must never keep a closing window alive.
            await Task.yield()
            guard let self else { return }
            guard !shouldSuppressObservationSideEffects else { return }
            performWindowTitleUpdateIfWorkspaceAvailable()
        }
    }

    @MainActor
    func performWindowTitleUpdateIfWorkspaceAvailable() {
        applyCoherentWindowTitle()
        #if DEBUG
            windowTitleResolutionDidCompleteHandlerForTesting?()
        #endif
    }

    // ------------------------------------------------------------------
    // MARK: – MCP server helpers (simple wrappers)

    /// ------------------------------------------------------------------
    func startMCPServer() {
        Task { await WindowState.sharedMCPService.join(windowID: windowID) }
    }

    func stopMCPServer() {
        Task { await WindowState.sharedMCPService.leave(windowID: windowID) }
    }
}
