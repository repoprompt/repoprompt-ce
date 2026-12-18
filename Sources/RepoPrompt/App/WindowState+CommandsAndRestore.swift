import AppKit
import Combine
import Foundation
import os
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

extension WindowState {
    // MARK: - Command handling

    /// Decodes percent-encodings and expands '~' in a file path
    func decodeAndExpandTilde(_ rawPath: String) -> String {
        // Decode percent-encoded strings, e.g. "%7E" -> "~", "%20" -> " "
        guard let decoded = rawPath.removingPercentEncoding else {
            return (rawPath as NSString).expandingTildeInPath
        }
        // Then expand '~'
        return (decoded as NSString).expandingTildeInPath
    }

    func enqueueCommand(
        _ command: AppCommand,
        completion: AppCommandCompletion? = nil
    ) {
        let folderRoute: FolderRouteState = if let folderPath = command.folderPath, !folderPath.isEmpty {
            .unresolved(expectedRoot: WorkspaceRootSetKey(paths: [folderPath]))
        } else {
            .notRequested
        }
        enqueueCommand(command, folderRoute: folderRoute, completion: completion)
    }

    func enqueueCommand(
        _ command: AppCommand,
        folderRoute: FolderRouteState,
        completion: AppCommandCompletion? = nil
    ) {
        let queuedCommand = AppCommandLifetime(
            command: command,
            folderRoute: folderRoute,
            windowID: windowID,
            completion: completion
        )
        enqueueQueuedCommand(queuedCommand)
    }

    func enqueueQueuedCommand(_ queuedCommand: AppCommandLifetime) {
        guard !isClosing else {
            queuedCommand.windowClosed(in: windowID)
            return
        }
        commandQueue.append(queuedCommand)
        #if DEBUG
            guard automaticallyProcessesEnqueuedCommands else { return }
        #endif
        if workspaceManager.isInitialized {
            Task { await processCommands() }
        }
    }

    /// Applies a restore entry to this window. `completion` is invoked exactly once,
    /// after the restore attempt finished (successfully or not) or when the entry is
    /// skipped, so callers can release restore-in-progress guards.
    func applyWindowRestoreEntry(_ entry: WindowSessionEntry, completion: (() -> Void)? = nil) {
        guard !isClosing else {
            completion?()
            return
        }
        guard !entry.isEphemeral, !entry.isSystemWorkspace else {
            completion?()
            return
        }
        // Protection is armed at acceptance, not dispatch: termination can persist the session
        // before the restore (or failed startup) runs. The newer state is installed before the
        // displaced completion runs so reentrant capture or explicit intent sees it.
        let displacedCompletion = restoreLifetime.accept(entry, completion: completion)
        windowStatesManager?.windowRestoreExecutionDidChange()
        displacedCompletion?()
        StartupPhaseLog.mark(.restoreEntryAssigned, window: windowID)
        applyRestoredMCPToolsPreference(entry.mcpToolsEnabled)
        applyPendingRestoreEntryIfPossible()
    }

    /// A restored window keeps its own MCP tools switch (#143). The preference is independent of
    /// the workspace the entry names, so it applies at acceptance rather than after the switch.
    /// New windows keep seeding from the global default inside `MCPServerViewModel`; a `nil`
    /// (legacy) preference leaves that seeding untouched, and the global default is never written.
    func applyRestoredMCPToolsPreference(_ preference: Bool?) {
        guard let preference else { return }
        // Compared inside the task so the view model's own auto-start seeding task, enqueued at
        // composition, has already recorded its intent; a redundant transition is then skipped.
        Task { [weak self] in
            guard let self, preference != mcpServer.windowToolsAreRequested else { return }
            _ = await mcpServer.setWindowToolsEnabled(preference)
        }
    }

    /// Completes a not-yet-dispatched restore exactly once without dispatching it. Its protection
    /// is untouched, so session capture keeps the requested entry if explicit intent is refused.
    func retirePendingRestoreEntry() {
        let completion = restoreLifetime.retirePending()
        windowStatesManager?.windowRestoreExecutionDidChange()
        completion?()
    }

    func awaitWorkspaceRoutingReadiness(for workspaceID: UUID? = nil) async {
        guard !isClosing, !Task.isCancelled else { return }
        if let workspaceID, workspaceManager.workspace(withID: workspaceID) != nil { return }
        await workspaceManager.awaitInitialized()
        guard !isClosing, !Task.isCancelled, !workspaceManager.hasAcceptedDomainCatalogForRestoration else { return }
        await domainWorkspacePresentationBridge?.awaitInitialProjection()
    }

    var canDispatchPendingRestoreEntry: Bool {
        workspaceManager.isInitialized && workspaceManager.hasAcceptedDomainCatalogForRestoration
    }

    func applyPendingRestoreEntryIfPossible() {
        guard !isClosing, restoreLifetime.hasPendingEntry else { return }
        guard canDispatchPendingRestoreEntry else {
            releasePendingRestoreCompletionIfCatalogFailed()
            return
        }
        guard !isRestoreDispatchScheduled else { return }
        isRestoreDispatchScheduled = true
        StartupPhaseLog.mark(.restoreDispatchEnqueue, window: windowID)
        Task {
            self.isRestoreDispatchScheduled = false
            // Enqueueing is not dispatch: close, explicit intent, a newer acceptance, or a
            // reconciliation fence can intervene before this task runs. Recheck readiness and
            // claim the entry in the same turn; an unready entry stays pending for the next
            // accepted chooser publication instead of resolving as unavailable.
            guard !self.isClosing else { return }
            guard self.canDispatchPendingRestoreEntry else {
                self.releasePendingRestoreCompletionIfCatalogFailed()
                return
            }
            guard let dispatch = self.restoreLifetime.takePendingForDispatch() else { return }
            self.windowStatesManager?.windowRestoreExecutionDidChange()
            await self.restoreWorkspace(from: dispatch.entry, acceptanceSequence: dispatch.acceptanceSequence)
            self.restoreLifetime.finishDispatch(acceptanceSequence: dispatch.acceptanceSequence)
            self.windowStatesManager?.windowRestoreExecutionDidChange()
            // The dispatch owns this acceptance's completion, even if a newer acceptance
            // arrived while it ran.
            dispatch.completion?()
        }
    }

    /// A failed catalog may never be accepted, so it must not hold the run-wide restore
    /// persistence gate. The entry stays pending and protected: session capture keeps the saved
    /// identity, and a later accepted catalog still dispatches it.
    ///
    /// An *accepted* incomplete catalog still carries a non-nil warning failure for unrelated
    /// unavailable members; when `hasAcceptedDomainCatalogForRestoration` is already true, we are
    /// only waiting on `isInitialized` and must not release the restore completion early.
    func releasePendingRestoreCompletionIfCatalogFailed() {
        guard !workspaceManager.hasAcceptedDomainCatalogForRestoration,
              workspaceManager.workspaceChooserPresentation.failure != nil
        else { return }
        let previouslyAbandoned = restoreLifetime.abandonedRestoreCount
        let completion = restoreLifetime.releasePendingCompletion()
        if restoreLifetime.abandonedRestoreCount != previouslyAbandoned {
            windowStatesManager?.windowRestoreExecutionDidChange()
        }
        completion?()
    }

    func restoreWorkspace(from entry: WindowSessionEntry, acceptanceSequence: UInt64) async {
        let restoreSpan = StartupPhaseLog.begin(.restoreWorkspace, window: windowID)
        var resolvedTarget = 0
        var switchOutcome: StartupPhaseLog.SwitchOutcome?
        defer {
            var fields = ["resolved": resolvedTarget]
            if let switchOutcome {
                fields["switch_result"] = switchOutcome.rawValue
            }
            restoreSpan.end(extraFields: fields)
        }
        #if DEBUG
            let restoreStartMS = WorkspaceRestorePerfLog.timestampMSIfEnabled()
        #endif
        // Protection was armed when this entry was accepted and is released only once a real
        // workspace is published after that acceptance. Resolving a target does not prove the
        // switch took, so releasing on resolution alone would let a refused switch persist the
        // Default fallback over the snapshot.
        if let target = resolveWorkspace(for: entry) {
            resolvedTarget = 1
            #if DEBUG
                WorkspaceRestorePerfLog.log(
                    "restore.window workspaceResolved windowID=\(windowID) workspaceID=\(WorkspaceRestorePerfLog.shortID(target.id)) workspaceName=\(target.name) entryWorkspaceID=\(WorkspaceRestorePerfLog.shortID(entry.workspaceID))"
                )
            #endif
            let result = await workspaceManager.requestWorkspaceSwitch(
                to: target, saveState: true, reason: "restore"
            )
            switchOutcome = StartupPhaseLog.SwitchOutcome(result)
            #if DEBUG
                if let restoreStartMS {
                    WorkspaceRestorePerfLog.log(
                        "restore.window workspaceApplied windowID=\(windowID) workspaceID=\(WorkspaceRestorePerfLog.shortID(target.id)) duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: restoreStartMS))"
                    )
                }
            #endif
            return
        }

        #if DEBUG
            if let restoreStartMS {
                WorkspaceRestorePerfLog.log(
                    "restore.window workspaceMissing windowID=\(windowID) entryWorkspaceID=\(WorkspaceRestorePerfLog.shortID(entry.workspaceID)) entryName=\(entry.workspaceName ?? "nil") duration=\(WorkspaceRestorePerfLog.formatElapsedMS(since: restoreStartMS))"
                )
            }
        #endif
        // Keep the accepted restore entry when its exact identity is unavailable, including
        // System entries. The existing per-window notice makes the retained entry actionable.
        let label = entry.workspaceName.flatMap { $0.isEmpty ? nil : "\"\($0)\"" } ?? "saved workspace"
        let identity = entry.workspaceID.map { "\(label) (\($0.uuidString))" } ?? label
        let isRecoveryCopy = entry.workspaceID.flatMap { workspaceManager.workspace(withID: $0) }?
            .consolidatedIntoWorkspaceID != nil
        let explanation = isRecoveryCopy
            ? "is a consolidated recovery copy. Restore it before opening it."
            : "is unavailable in the workspace catalog. Restore it or choose another workspace."
        let error = NSError(domain: "WindowSessionRestore", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "The \(identity) \(explanation) This window's saved restore entry has been kept."
        ])
        workspaceManager.reportWindowRestoreFailure(error, workspaceID: entry.workspaceID)
    }

    /// Clear on an actual published departure, not a later capture/switch-flag observation. An
    /// ephemeral/unloaded stop must not resurrect an older persistent identity on return.
    func noteActiveWorkspacePublishedForCapture(_ workspaceID: UUID?) {
        guard let workspaceID else {
            lastCoherentSessionEntry = nil
            return
        }
        if let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceID }),
           workspace.isEphemeral
        {
            lastCoherentSessionEntry = nil
        }
    }

    func makeLiveSessionEntry(for workspace: WorkspaceModel) -> WindowSessionEntry {
        let manager = windowStatesManager ?? WindowStatesManager.shared
        return WindowSessionEntry(
            windowKind: kind,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            isSystemWorkspace: false,
            isEphemeral: workspace.isEphemeral,
            primaryRepoPath: workspace.repoPaths.first.map { ($0 as NSString).expandingTildeInPath },
            lastFocused: manager.isWindowDurablyLastFocused(windowID) ?? isCurrentlyFocused,
            workspaceInstanceNumber: workspaceInstanceNumber(for: workspace.id),
            mcpToolsEnabled: terminationMCPToolsPreference ?? mcpServer.windowToolsAreRequested,
            frame: frameDescriptor,
            isMiniaturized: sessionMiniaturized,
            lastFocusedAt: manager.lastUserFocusedAt(forWindowID: windowID)
        )
    }

    func mcpToolsRequestDidChange() {
        guard !isClosing, !(windowStatesManager ?? WindowStatesManager.shared).isTerminating else { return }
        #if DEBUG
            mcpToolsPersistRequestObserverForTesting?(sessionCaptureCandidate().entry)
        #endif
        windowStatesManager?.persistWindowSession(reason: "mcpToolsEnabled:\(windowID)")
    }

    /// Pins the MCP tools request for every session capture from here on. Called synchronously by
    /// `WindowStatesManager.signalTermination()` before `stopAllServers()` clears the live request;
    /// idempotent, so the `applicationWillTerminate` fallback cannot re-pin a torn-down value.
    func freezeMCPToolsPreferenceForTermination() {
        guard terminationMCPToolsPreference == nil else { return }
        terminationMCPToolsPreference = mcpServer.windowToolsAreRequested
    }

    /// Assignment installation captures immediately, even if no ordinary persist happened before
    /// the next switch. Nil during termination leaves the last complete persistent entry intact.
    func refreshCoherentSessionEntry() {
        guard let workspace = workspaceManager.activeWorkspace,
              !workspace.isEphemeral
        else {
            lastCoherentSessionEntry = nil
            return
        }
        guard workspaceInstanceNumber(for: workspace.id) != nil else { return }
        lastCoherentSessionEntry = makeLiveSessionEntry(for: workspace)
    }

    /// This window's session-capture decision, computed from the authoritative live selection.
    /// Explicit-close exclusion and persistence gating stay in `WindowStatesManager`, so a
    /// closing window still reports its candidate here.
    func sessionCaptureCandidate() -> WindowSessionCaptureCandidate {
        let workspace = workspaceManager.activeWorkspace
        let selection: WindowRestoreLifetime.LiveSelection = switch workspace {
        case nil: .none
        case let workspace? where workspace.isEphemeral: .ephemeral
        case .some: .persistent
        }

        switch restoreLifetime.captureDisposition(for: selection) {
        case .omit:
            return WindowSessionCaptureCandidate(windowID: windowID, entry: nil)
        case var .preserve(entry):
            entry.frame = frameDescriptor ?? entry.frame
            entry.isMiniaturized = sessionMiniaturized ?? entry.isMiniaturized
            return WindowSessionCaptureCandidate(windowID: windowID, entry: entry)
        case .captureLive:
            guard let workspace else {
                return WindowSessionCaptureCandidate(windowID: windowID, entry: nil)
            }
            if !workspace.isEphemeral,
               workspaceInstanceNumber(for: workspace.id) == nil
            {
                guard var retained = lastCoherentSessionEntry else {
                    return WindowSessionCaptureCandidate(windowID: windowID, entry: nil)
                }
                let isOutgoingSwitchGap = workspaceManager.isSwitchingWorkspace
                    && workspaceManager.activeWorkspaceSwitch.map { activity in
                        activity.targetWorkspaceID == workspace.id
                            && activity.previousWorkspaceID == retained.workspaceID
                            && activity.previousWorkspaceID != workspace.id
                    } == true
                let isTerminatingCurrentIdentity = (windowStatesManager ?? WindowStatesManager.shared).isTerminating
                    && retained.workspaceID == workspace.id
                guard isOutgoingSwitchGap || isTerminatingCurrentIdentity else {
                    return WindowSessionCaptureCandidate(windowID: windowID, entry: nil)
                }
                // Only a proven switch gap retains outgoing metadata. Live MCP stays unassigned.
                let manager = windowStatesManager ?? WindowStatesManager.shared
                retained.lastFocused = manager.isWindowDurablyLastFocused(windowID) ?? isCurrentlyFocused
                retained.lastFocusedAt = manager.lastUserFocusedAt(forWindowID: windowID) ?? retained.lastFocusedAt
                retained.frame = frameDescriptor ?? retained.frame
                retained.isMiniaturized = sessionMiniaturized ?? retained.isMiniaturized
                return WindowSessionCaptureCandidate(windowID: windowID, entry: retained)
            }
            let entry = makeLiveSessionEntry(for: workspace)
            lastCoherentSessionEntry = workspace.isEphemeral ? nil : entry
            return WindowSessionCaptureCandidate(windowID: windowID, entry: entry)
        }
    }

    func resolveWorkspace(for entry: WindowSessionEntry) -> WorkspaceModel? {
        guard !entry.isSystemWorkspace else { return nil }
        // A saved UUID is authoritative. Paths and names are legacy hints, never substitutes
        // for a missing identity (especially when a same-named recovery copy survives).
        if let id = entry.workspaceID {
            guard workspaceManager.isWorkspaceAvailableForWindowRestoration(id) else { return nil }
            return workspaceManager.workspace(withID: id)
        }

        let candidates = workspaceManager.workspaces.filter {
            workspaceManager.isWorkspaceAvailableForWindowRestoration($0.id)
        }
        if let path = entry.primaryRepoPath {
            let expanded = (path as NSString).expandingTildeInPath
            let matches = candidates.filter { workspace in
                workspace.repoPaths.contains { repoPath in
                    (repoPath as NSString).expandingTildeInPath == expanded
                }
            }
            if !matches.isEmpty {
                return matches.count == 1 ? matches.first : nil
            }
        }

        if let name = entry.workspaceName, !name.isEmpty {
            let matches = candidates.filter { $0.name == name }
            return matches.count == 1 ? matches.first : nil
        }

        return nil
    }

    // No workspace creation fallback; restoration is best-effort for existing workspaces only.

    func processCommands() async {
        guard !isProcessingCommandQueue else { return }
        isProcessingCommandQueue = true
        defer { isProcessingCommandQueue = false }

        while let queuedCommand = commandQueue.first {
            guard queuedCommand.beginExecution(in: windowID) else {
                commandQueue.removeFirst()
                continue
            }
            let outcome: CommandHandlingOutcome = if Task.isCancelled {
                .terminal(.cancelled)
            } else if isClosing {
                .terminal(.failed(.windowClosed))
            } else {
                await handleCommand(queuedCommand)
            }

            // Close retains the executing entry. Detach it before any transition
            // can invoke a completion that reenters this window's queue.
            commandQueue.removeFirst()
            switch outcome {
            case let .terminal(result):
                queuedCommand.finish(result, in: windowID)
            case let .retry(expectedRoot, failure):
                if queuedCommand.retry(expectedRoot: expectedRoot, failure: failure, in: windowID) {
                    commandQueue.insert(queuedCommand, at: 0)
                }
            case let .forward(targetWindow, folderRoute):
                if queuedCommand.transfer(to: targetWindow.windowID, route: folderRoute, from: windowID) {
                    targetWindow.enqueueQueuedCommand(queuedCommand)
                }
            }
        }
    }

    func failUnstartedCommandsForWindowClose() {
        let closingCommands = commandQueue
        commandQueue.removeAll { !$0.isExecuting(in: windowID) }
        for command in closingCommands {
            command.windowClosed(in: windowID)
        }
    }

    @MainActor
    func routeToAgentSession(
        _ route: AgentSessionDeepLinkRoute, validatedWorkspace: WorkspaceModel, canReadRunningTranscript: Bool = false
    ) async -> AgentSessionRouteResult {
        let departure = workspaceManager.activeWorkspaceID
        func canNavigate() -> Bool {
            !Task.isCancelled && !isClosing && !hasUnfinishedRestoreExecution && workspaceManager.isInitialized
                && !workspaceManager.isSwitchingWorkspace && workspaceManager.activeWorkspaceSwitch == nil
        }
        guard canNavigate(), validatedWorkspace.id == route.workspaceID else { return .workspaceUnavailable }
        let workspace = departure == route.workspaceID ? workspaceManager.activeWorkspace : validatedWorkspace
        guard let workspace, workspace.id == route.workspaceID,
              !workspace.composeTabsDecodeWasLossy else { return .workspaceUnavailable }
        guard AppDeepLinkRouter.containsAgentDeepLinkTab(route.tabID, in: workspace) else { return .tabUnavailable }

        if let shared = await AgentSharedSessionRouter.routeIfEligible(
            window: self, route: route, workspace: workspace, departureWorkspaceID: departure,
            canReadRunningTranscript: canReadRunningTranscript, canNavigate: canNavigate
        ) { return shared }

        focusWindowIfPossible()
        guard canNavigate(), workspaceManager.activeWorkspaceID == departure else { return .workspaceUnavailable }
        if departure != route.workspaceID {
            let switchResult = await requestAgentDeepLinkWorkspaceSwitch(to: workspace)
            if !switchResult.didSwitch {
                return .workspaceSwitchBlocked(switchResult.message)
            }
        }

        guard canNavigate(), workspaceManager.activeWorkspaceID == route.workspaceID else { return .workspaceUnavailable }
        let result = await navigateAgentDeepLinkTab(route.tabID, sessionID: route.sessionID, workspaceID: route.workspaceID) { [weak self] in
            self?.finishAgentRoutePresentation(route)
        }
        guard result == .routed else { return result }
        guard canNavigate(), let activeWorkspace = workspaceManager.activeWorkspace,
              activeWorkspace.id == route.workspaceID else { return .workspaceUnavailable }
        guard AppDeepLinkRouter.containsAgentDeepLinkTab(route.tabID, in: activeWorkspace) else { return .tabUnavailable }
        finishAgentRoutePresentation(route)
        return .routed
    }

    func finishAgentRoutePresentation(_ route: AgentSessionDeepLinkRoute) {
        guard !Task.isCancelled, !isClosing, !hasUnfinishedRestoreExecution, workspaceManager.isInitialized,
              !workspaceManager.isSwitchingWorkspace, workspaceManager.activeWorkspaceSwitch == nil,
              let activeWorkspace = workspaceManager.activeWorkspace, activeWorkspace.id == route.workspaceID,
              AppDeepLinkRouter.containsAgentDeepLinkTab(route.tabID, in: activeWorkspace),
              promptManager.activeComposeTabID == route.tabID else { return }
        if let window = nsWindow {
            window.makeKeyAndOrderFront(nil)
        } else {
            focusWindowIfPossible()
        }
        if route.interactionID != nil {
            agentModeViewModel.notificationAttention.revealRequests.send(route.tabID)
        }
    }

    func navigateAgentDeepLinkTab(
        _ tabID: UUID, sessionID: UUID?, workspaceID: UUID, workspaceLink: Bool = false,
        lookupIsCurrent: (@MainActor () -> Bool)? = nil,
        existingVisitIntent: UUID? = nil, onDeferredSuccess: (@MainActor () -> Void)? = nil
    ) async -> AgentSessionRouteResult {
        guard lookupIsCurrent?() != false, !isClosing, !Task.isCancelled, !workspaceManager.isSwitchingWorkspace,
              let activeWorkspace = workspaceManager.activeWorkspace,
              activeWorkspace.id == workspaceID
        else {
            return .workspaceUnavailable
        }

        let tabIsActive = activeWorkspace.composeTabs.contains(where: { $0.id == tabID })
        let tabIsStashed = activeWorkspace.stashedTabs.contains(where: { $0.tab.id == tabID })
        guard tabIsActive || tabIsStashed else {
            return .tabUnavailable
        }

        let lookup = lookupIsCurrent.map { AgentModeViewModel.SessionLookup(isCurrent: $0) }
        let visitRegistry = workspaceLink ? nil : agentModeViewModel.preparedSessionRuntimes
        let visitSessionID = sessionID ?? workspaceManager.activeAgentSessionID(forTabID: tabID, inWorkspaceID: workspaceID)
        let visitIntent = existingVisitIntent ?? visitSessionID.flatMap { visitRegistry?.beginRuntimeVisitIntent($0) }
        func visitIsCurrent() -> Bool {
            guard let visitSessionID, let visitRegistry else { return true }
            return visitRegistry.isRuntimeVisitIntentCurrent(visitSessionID, intent: visitIntent)
        }
        let resume: @MainActor (UUID) async -> Void = { [weak self] intent in
            guard let self else { return }
            let result = await navigateAgentDeepLinkTab(
                tabID, sessionID: sessionID, workspaceID: workspaceID, existingVisitIntent: intent, onDeferredSuccess: onDeferredSuccess
            )
            if result == .routed { onDeferredSuccess?() }
        }

        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        let preparedTarget = visitSessionID.flatMap { visitRegistry?.hasPreparedRuntime($0) == true ? $0 : nil }
        if let target = sessionID ?? preparedTarget {
            let activationResult = await agentModeViewModel.activateRoutedAgentSession(
                tabID: tabID,
                sessionID: target,
                workspace: activeWorkspace,
                workspaceLink: workspaceLink,
                restoringStashedCarrier: tabIsStashed && !tabIsActive,
                visitIntent: visitIntent,
                lookup: lookup,
                resumePreparedVisit: resume
            )
            guard activationResult == .ready else {
                return agentSessionRouteResult(for: activationResult)
            }
        }

        if workspaceLink, isClosing || Task.isCancelled || workspaceManager.activeWorkspaceID != workspaceID || workspaceManager.isSwitchingWorkspace {
            return .workspaceUnavailable
        }
        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        if let lookupIsCurrent {
            guard lookupIsCurrent(), let current = workspaceManager.activeWorkspace,
                  current.composeTabs.contains(where: { $0.id == tabID }) == tabIsActive,
                  current.stashedTabs.first(where: { $0.tab.id == tabID })?.id == activeWorkspace.stashedTabs.first(where: { $0.tab.id == tabID })?.id
            else { return .sessionUnavailable }
            // Restoring by tab ID ultimately looks up the stash by its wrapper ID.
            if tabIsStashed {
                guard let stash = current.stashedTabs.first(where: { $0.tab.id == tabID }),
                      current.stashedTabs.count(where: { $0.id == stash.id }) == 1 else { return .sessionUnavailable }
            }
        }
        if tabIsStashed {
            guard await promptManager.restoreStashedComposeTab(containingTabID: tabID) != nil else {
                return .tabUnavailable
            }
        } else if promptManager.activeComposeTabID != tabID {
            await promptManager.switchComposeTab(tabID)
        }

        guard promptManager.activeComposeTabID == tabID else {
            return .tabUnavailable
        }
        guard let finalWorkspace = workspaceManager.activeWorkspace,
              finalWorkspace.id == workspaceID
        else {
            return .workspaceUnavailable
        }
        if let lookupIsCurrent {
            guard lookupIsCurrent() else { return .sessionUnavailable }
            // A canonical stash has no active runtime until its tab has been restored.
            if tabIsStashed {
                let result = await agentModeViewModel.activateRoutedAgentSession(
                    tabID: tabID, sessionID: sessionID, workspace: finalWorkspace,
                    workspaceLink: true, lookup: lookup
                )
                guard result == .ready else { return agentSessionRouteResult(for: result) }
            }
            guard lookupIsCurrent(), agentModeViewModel.sessions[tabID]?.activeAgentSessionID == sessionID else {
                return .sessionUnavailable
            }
        }
        if workspaceLink { return .routed }
        guard visitIsCurrent() else { return .blockedByActiveDifferentSession }
        let finalActivationResult = await agentModeViewModel.activateRoutedAgentSession(
            tabID: tabID,
            sessionID: sessionID,
            workspace: finalWorkspace,
            visitIntent: visitIntent,
            resumePreparedVisit: resume
        )
        guard finalActivationResult == .ready else {
            return agentSessionRouteResult(for: finalActivationResult)
        }
        return .routed
    }

    func requestAgentDeepLinkWorkspaceSwitch(to workspace: WorkspaceModel) async -> WorkspaceSwitchResult {
        await workspaceManager.requestWorkspaceSwitch(
            to: workspace, saveState: true, reason: WorkspaceManagerViewModel.agentDeepLinkSwitchReason
        )
    }

    /// Whether the given agent session is the transcript the user is looking at in this window.
    func isAgentSessionVisible(tabID: UUID, sessionID: UUID?) -> Bool {
        guard !isClosing, isCurrentlyFocused else { return false }
        return agentModeViewModel.isAgentSessionDisplayed(tabID: tabID, sessionID: sessionID)
    }

    func agentSessionRouteResult(for activationResult: AgentRouteSessionActivationResult) -> AgentSessionRouteResult {
        switch activationResult {
        case .ready:
            .routed
        case .sessionNotFound:
            .sessionUnavailable
        case .sessionWorkspaceMismatch, .sessionTabMismatch:
            .sessionMismatch
        case .blockedByActiveDifferentSession:
            .blockedByActiveDifferentSession
        }
    }

    // MARK: - Handling URL commands

    func decodeOpenCommand(from url: URL) -> AppCommand? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              AppDeepLinkURLScheme.isSupported(components.scheme)
        else {
            return nil
        }
        return decodeOpenCommand(from: components)
    }

    func handleIncomingURL(_ url: URL) {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              AppDeepLinkURLScheme.isSupported(comps.scheme)
        else {
            return
        }

        // Check for prompt opener URLs first
        if comps.host?.lowercased() == "prompt" {
            let title = comps.queryItems?.first(where: { $0.name == "title" })?.value?
                .removingPercentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Untitled Prompt"
            let content = comps.queryItems?.first(where: { $0.name == "content" })?.value?
                .removingPercentEncoding ?? ""

            /// Optional "focus" flag still works
            func flag(_ name: String) -> Bool? {
                guard let v = comps.queryItems?.first(where: { $0.name == name })?.value else { return nil }
                switch v.lowercased() { case "1", "true": return true
                case "0", "false": return false
                default: return nil }
            }
            let focusFlag = flag("focus")

            let cmd = AppCommand(
                workspaceName: nil,
                fileList: [],
                promptText: nil,
                folderPath: nil,
                newPrompt: (title, content),
                focus: focusFlag,
                ephemeral: nil,
                persist: nil
            )

            // Send to a window exactly the same way we already do for /open
            if focusFlag == true,
               let wsMgr = windowStatesManager,
               let front = wsMgr.latestWindowState
            { // fall back to latest-created
                front.enqueueCommand(cmd)
            } else {
                enqueueCommand(cmd)
            }
            return // ← we handled the prompt command
        }

        guard let command = decodeOpenCommand(from: comps) else {
            return
        }
        enqueueCommand(command)
    }

    func decodeOpenCommand(from components: URLComponents) -> AppCommand? {
        guard components.host?.lowercased() == "open" else {
            return nil
        }

        var rawFolderPath = components.path
        if rawFolderPath.hasPrefix("/") {
            rawFolderPath.removeFirst()
        }
        let folderPath = rawFolderPath.isEmpty ? nil : decodeAndExpandTilde(rawFolderPath)

        let workspaceName = components.queryItems?
            .filter { $0.name == "workspace" }
            .compactMap { $0.value?.trimmingCharacters(in: .whitespaces) }
            .last

        let fileList: [String] = components.queryItems?
            .filter { $0.name == "files" }
            .compactMap(\.value)
            .flatMap { $0.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) } }
            .map { decodeAndExpandTilde($0) }
            ?? []

        let promptParts = components.queryItems?
            .filter { $0.name == "prompt" }
            .compactMap { $0.value?.removingPercentEncoding }
            ?? []
        let promptText = promptParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let finalPrompt = promptText.isEmpty ? nil : promptText

        func boolFromQuery(_ name: String) -> Bool? {
            guard let value = components.queryItems?.first(where: { $0.name == name })?.value else {
                return nil
            }
            switch value.lowercased() {
            case "true", "1":
                return true
            case "false", "0":
                return false
            default:
                return nil
            }
        }

        return AppCommand(
            workspaceName: workspaceName,
            fileList: fileList,
            promptText: finalPrompt,
            folderPath: folderPath,
            newPrompt: nil,
            focus: boolFromQuery("focus"),
            ephemeral: boolFromQuery("ephemeral"),
            persist: boolFromQuery("persist")
        )
    }

    @MainActor
    func handleCommand(_ queuedCommand: AppCommandLifetime) async -> CommandHandlingOutcome {
        let command = queuedCommand.command
        if let folderPath = command.folderPath, !folderPath.isEmpty {
            return await handleFolderCommand(
                queuedCommand,
                folderPath: folderPath,
                shouldBeEphemeral: command.ephemeral == true || command.persist == false
            )
        }
        return await handleNonFolderCommand(queuedCommand)
    }

    func handleFolderCommand(
        _ queuedCommand: AppCommandLifetime,
        folderPath: String,
        shouldBeEphemeral: Bool
    ) async -> CommandHandlingOutcome {
        let folderURL = URL(fileURLWithPath: folderPath).standardizedFileURL
        let expectedRoot = WorkspaceRootSetKey(paths: [folderURL.path])
        guard !expectedRoot.isEmpty,
              queuedCommand.folderRoute.expectedRoot == expectedRoot
        else {
            return .terminal(.failed(.invalidFolder))
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            return .terminal(.failed(.invalidFolder))
        }

        let resolution = await resolveFolderTarget(
            for: queuedCommand,
            folderURL: folderURL,
            expectedRoot: expectedRoot,
            shouldBeEphemeral: shouldBeEphemeral
        )
        let target: ResolvedFolderTarget
        switch resolution {
        case let .resolved(resolvedTarget):
            target = resolvedTarget
        case let .retry(expectedRoot, failure):
            return .retry(expectedRoot: expectedRoot, failure: failure)
        case let .terminal(result):
            return .terminal(result)
        }

        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }

        if let forwardingOutcome = forwardingOutcome(
            for: target,
            expectedRoot: expectedRoot,
            queuedCommand: queuedCommand
        ) {
            return forwardingOutcome
        }

        let switchResult = await workspaceManager.activateFolderOpenWorkspace(
            target.workspace,
            expectedRoot: expectedRoot,
            activationState: target.activationState,
            policy: .appCommand
        )
        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }
        switch switchResult {
        case .switched:
            break
        case .cancelled:
            return .terminal(.cancelled)
        case .blocked:
            return .terminal(.failed(.workspaceSwitchBlocked))
        }

        guard let activeWorkspace = workspaceManager.activeWorkspace,
              activeWorkspace.id == target.workspace.id
        else {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }
        let admitsLocalEphemeralTarget = activeWorkspace.isEphemeral
            && target.source.permitsLocalEphemeralAdmission
        guard WorkspaceFolderOpenResolver.bestEligibleMatch(
            forFolderPath: folderURL.path,
            in: [activeWorkspace],
            admittingEphemeral: admitsLocalEphemeralTarget
        )?.id == target.workspace.id else {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }

        if !admitsLocalEphemeralTarget {
            let selection: WorkspaceManagerViewModel.PersistentFolderOpenSelection
            do {
                selection = try await workspaceManager.persistentFolderOpenSelection(forFolderPath: folderURL.path)
            } catch is CancellationError {
                return .terminal(.cancelled)
            } catch {
                return .terminal(commandInterruptionResult() ?? .failed(.authorityFailure))
            }
            if let interruption = commandInterruptionResult() {
                return .terminal(interruption)
            }
            if case .recoveryBlocked = selection {
                return .terminal(.failed(.authorityFailure))
            }
            guard case let .matched(authoritativeTarget) = selection,
                  authoritativeTarget.id == target.workspace.id,
                  WorkspaceFolderOpenResolver.containsExactRoot(expectedRoot, in: authoritativeTarget),
                  WorkspaceFolderOpenResolver.bestEligibleMatch(
                      forFolderPath: folderURL.path,
                      in: [authoritativeTarget]
                  )?.id == target.workspace.id
            else {
                return .retry(
                    expectedRoot: expectedRoot,
                    failure: .routeChangedAfterRetry
                )
            }
        }

        guard let payloadAdmissionWorkspace = workspaceManager.activeWorkspace,
              payloadAdmissionWorkspace.id == target.workspace.id,
              WorkspaceFolderOpenResolver.bestEligibleMatch(
                  forFolderPath: folderURL.path,
                  in: [payloadAdmissionWorkspace],
                  admittingEphemeral: payloadAdmissionWorkspace.isEphemeral
                      && target.source.permitsLocalEphemeralAdmission
              )?.id == target.workspace.id
        else {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }

        guard applyStoredPromptIfNeeded(queuedCommand.command) else {
            return .terminal(.failed(.payloadApplicationFailed))
        }
        return await applyRemainingPayload(queuedCommand.command)
    }

    func resolveFolderTarget(
        for queuedCommand: AppCommandLifetime,
        folderURL: URL,
        expectedRoot: WorkspaceRootSetKey,
        shouldBeEphemeral: Bool
    ) async -> FolderTargetResolution {
        if case let .pendingPersistentPublication(publication) = queuedCommand.folderRoute {
            return await resolvePendingPersistentFolderTarget(
                publication,
                for: queuedCommand,
                folderURL: folderURL,
                expectedRoot: expectedRoot
            )
        }
        if shouldBeEphemeral {
            return await resolveEphemeralFolderTarget(
                folderURL: folderURL,
                expectedRoot: expectedRoot
            )
        }

        switch queuedCommand.folderRoute {
        case .notRequested:
            return .terminal(.failed(.invalidFolder))
        case .unresolved, .authorityExactRoot:
            return await resolvePersistentFolderTarget(
                for: queuedCommand,
                folderURL: folderURL,
                expectedRoot: expectedRoot
            )
        case .pendingPersistentPublication:
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        case .ephemeralLiveWindowSupplement:
            return .retry(
                expectedRoot: expectedRoot,
                failure: .workspaceUnavailable
            )
        }
    }

    func resolvePendingPersistentFolderTarget(
        _ publication: PendingPersistentWorkspacePublication,
        for queuedCommand: AppCommandLifetime,
        folderURL: URL,
        expectedRoot: WorkspaceRootSetKey
    ) async -> FolderTargetResolution {
        let activationState = workspaceManager.captureFolderOpenActivationState()
        guard publication.expectedRoot == expectedRoot else {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }

        do {
            let outcome = try await publication.join()
            guard outcome.disposition == .applied
                || outcome.disposition == .unchanged
                || outcome.disposition == .deduplicated
            else {
                return .retry(
                    expectedRoot: expectedRoot,
                    failure: .authorityFailure
                )
            }
        } catch is CancellationError {
            return .terminal(.cancelled)
        } catch {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .authorityFailure
            )
        }
        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }

        let selection: WorkspaceManagerViewModel.PersistentFolderOpenSelection
        do {
            selection = try await workspaceManager.persistentFolderOpenSelection(forFolderPath: folderURL.path)
        } catch is CancellationError {
            return .terminal(.cancelled)
        } catch {
            return .terminal(commandInterruptionResult() ?? .failed(.authorityFailure))
        }
        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }
        if case .recoveryBlocked = selection {
            return .terminal(.failed(.authorityFailure))
        }
        guard case let .matched(authoritativeWorkspace) = selection,
              authoritativeWorkspace.id == publication.workspaceID,
              WorkspaceFolderOpenResolver.containsExactRoot(expectedRoot, in: authoritativeWorkspace),
              WorkspaceFolderOpenResolver.bestEligibleMatch(
                  forFolderPath: folderURL.path,
                  in: [authoritativeWorkspace]
              )?.id == publication.workspaceID
        else {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }

        queuedCommand.recordPendingPublicationReuse()
        return .resolved(ResolvedFolderTarget(
            workspace: authoritativeWorkspace,
            source: .pendingPersistentPublication(publication),
            activationState: activationState
        ))
    }

    func resolvePersistentFolderTarget(
        for queuedCommand: AppCommandLifetime,
        folderURL: URL,
        expectedRoot: WorkspaceRootSetKey
    ) async -> FolderTargetResolution {
        do {
            let resolution = try await queuedCommand.resolvePersistentFolder(expectedRoot: expectedRoot) {
                try await workspaceManager.resolveOrCreatePersistentWorkspaceWithProvenance(
                    fromFolderURL: folderURL
                )
            }
            #if DEBUG
                if resolution.provenance == .created, resolution.creationCommitted {
                    persistentFolderCreationCommitDidRecordHandlerForTesting?(
                        resolution.workspace.id
                    )
                }
            #endif
            if let interruption = commandInterruptionResult() {
                return .terminal(interruption)
            }
            let workspace = resolution.workspace
            guard WorkspaceFolderOpenResolver.containsExactRoot(expectedRoot, in: workspace) else {
                return .retry(
                    expectedRoot: expectedRoot,
                    failure: .routeChangedAfterRetry
                )
            }
            return .resolved(ResolvedFolderTarget(
                workspace: workspace,
                source: .authority,
                activationState: resolution.activationState
            ))
        } catch is CancellationError {
            return .terminal(.cancelled)
        } catch let error as DomainWorkspaceAuthorityOperationError
            where error.outcome.diagnostic == "exact_root_selection_changed"
        {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        } catch let error as DomainWorkspaceAuthorityOperationError
            where error.outcome.errorCode == .workspaceUnavailable
        {
            return .retry(
                expectedRoot: expectedRoot,
                failure: .workspaceUnavailable
            )
        } catch {
            return .terminal(commandInterruptionResult() ?? .failed(.authorityFailure))
        }
    }

    func resolveEphemeralFolderTarget(
        folderURL: URL,
        expectedRoot: WorkspaceRootSetKey
    ) async -> FolderTargetResolution {
        let activationState = workspaceManager.captureFolderOpenActivationState()
        guard let routingCatalog = await workspaceManager.workspaceRoutingCatalogSnapshot() else {
            return .terminal(commandInterruptionResult() ?? .failed(.authorityFailure))
        }
        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }

        let selection: WorkspaceManagerViewModel.PersistentFolderOpenSelection
        do {
            selection = try await workspaceManager.persistentFolderOpenSelection(forFolderPath: folderURL.path)
        } catch is CancellationError {
            return .terminal(.cancelled)
        } catch {
            return .terminal(commandInterruptionResult() ?? .failed(.authorityFailure))
        }
        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }

        // Reserve excluded catalog IDs too, so stale ephemeral copies cannot replace their owners.
        let catalogWorkspaceIDs = Set(routingCatalog.map(\.id))
        var representations: [UUID: FolderCandidateRepresentation] = [:]
        for workspace in routingCatalog where workspace.isEphemeral {
            representations[workspace.id] = FolderCandidateRepresentation(
                workspace: workspace,
                source: .ephemeralLiveWindow(self)
            )
        }
        let recoveryBlocked: Bool
        switch selection {
        case let .matched(workspace):
            representations[workspace.id] = FolderCandidateRepresentation(
                workspace: workspace,
                source: .authority
            )
            recoveryBlocked = false
        case .noMatch:
            recoveryBlocked = false
        case .recoveryBlocked:
            recoveryBlocked = true
        case .changed:
            return .retry(
                expectedRoot: expectedRoot,
                failure: .routeChangedAfterRetry
            )
        }

        for workspace in workspaceManager.workspaces
            where workspace.isEphemeral
            && !catalogWorkspaceIDs.contains(workspace.id)
            && representations[workspace.id] == nil
        {
            representations[workspace.id] = FolderCandidateRepresentation(
                workspace: workspace,
                source: .ephemeralLiveWindow(self)
            )
        }
        let liveWindows = (windowStatesManager?.allWindows ?? [self]).filter { !$0.isClosing }
        for window in liveWindows {
            if let activeWorkspace = window.workspaceManager.activeWorkspace,
               activeWorkspace.isEphemeral,
               !catalogWorkspaceIDs.contains(activeWorkspace.id),
               representations[activeWorkspace.id] == nil
            {
                representations[activeWorkspace.id] = FolderCandidateRepresentation(
                    workspace: activeWorkspace,
                    source: .ephemeralLiveWindow(window)
                )
            }
        }

        let candidates = representations.values.map(\.workspace)
        if let winner = WorkspaceFolderOpenResolver.bestEligibleMatch(
            forFolderPath: folderURL.path,
            in: candidates,
            admittingEphemeral: true
        ), let representation = representations[winner.id] {
            return .resolved(ResolvedFolderTarget(
                workspace: winner,
                source: representation.source,
                activationState: activationState
            ))
        }

        if let interruption = commandInterruptionResult() {
            return .terminal(interruption)
        }
        // Blocked persistent recovery permits ephemeral reuse, but is not a no-match creation path.
        guard !recoveryBlocked else {
            return .terminal(.failed(.authorityFailure))
        }

        let workspace = workspaceManager.createWorkspace(
            name: workspaceManager.uniqueWorkspaceName(baseName: folderURL.lastPathComponent),
            repoPaths: [folderURL.path],
            ephemeral: true
        )
        return .resolved(ResolvedFolderTarget(
            workspace: workspace,
            source: .ephemeralLiveWindow(self),
            activationState: activationState
        ))
    }

    func forwardingOutcome(
        for target: ResolvedFolderTarget,
        expectedRoot: WorkspaceRootSetKey,
        queuedCommand: AppCommandLifetime
    ) -> CommandHandlingOutcome? {
        if case let .ephemeralLiveWindow(owningWindow) = target.source,
           owningWindow !== self
        {
            guard !owningWindow.isClosing else {
                return .terminal(.failed(.workspaceUnavailable))
            }
            guard queuedCommand.canForward(to: owningWindow.windowID)
            else {
                return .terminal(.failed(.routeChangedAfterRetry))
            }
            return .forward(
                owningWindow,
                target.source.route(
                    workspaceID: target.workspace.id,
                    expectedRoot: expectedRoot
                )
            )
        }

        guard queuedCommand.command.focus == true,
              let windowStatesManager,
              let activeWindow = windowStatesManager.allWindows.first(where: { window in
                  guard window !== self,
                        !window.isClosing,
                        queuedCommand.canForward(to: window.windowID),
                        let activeWorkspace = window.workspaceManager.activeWorkspace,
                        activeWorkspace.id == target.workspace.id
                  else {
                      return false
                  }
                  return WorkspaceFolderOpenResolver.containsExactRoot(
                      expectedRoot,
                      in: activeWorkspace
                  )
              })
        else {
            return nil
        }
        return .forward(
            activeWindow,
            target.source.route(
                workspaceID: target.workspace.id,
                expectedRoot: expectedRoot
            )
        )
    }

    func commandInterruptionResult() -> AppCommandExecutionResult? {
        if Task.isCancelled {
            return .cancelled
        }
        if isClosing {
            return .failed(.windowClosed)
        }
        return nil
    }

    func handleNonFolderCommand(
        _ queuedCommand: AppCommandLifetime
    ) async -> CommandHandlingOutcome {
        let command = queuedCommand.command
        if let name = command.workspaceName, !name.isEmpty,
           !workspaceManager.hasAcceptedDomainCatalogForRestoration,
           !workspaceManager.workspaces.contains(where: { $0.name == name })
        {
            await awaitWorkspaceRoutingReadiness()
            if let interruption = commandInterruptionResult() {
                return .terminal(interruption)
            }
            // An unsettled catalog cannot prove the name is free for creation.
            guard workspaceManager.hasAcceptedDomainCatalogForRestoration else {
                return .terminal(.failed(.authorityFailure))
            }
        }

        guard applyStoredPromptIfNeeded(command) else {
            return .terminal(.failed(.payloadApplicationFailed))
        }

        if command.newPrompt != nil, command.focus == true {
            NSApplication.shared.activate(ignoringOtherApps: true)
            focusWindowIfPossible()
        }
        if command.newPrompt != nil,
           command.workspaceName == nil,
           command.fileList.isEmpty,
           command.promptText == nil
        {
            return .terminal(.completed(workspaceID: workspaceManager.activeWorkspaceID))
        }

        if let workspaceName = command.workspaceName, !workspaceName.isEmpty {
            let targetWorkspace: WorkspaceModel
            if let existing = workspaceManager.workspaces.first(where: { $0.name == workspaceName }) {
                if command.ephemeral == true || command.persist == false,
                   let index = workspaceManager.workspaces.firstIndex(where: { $0.id == existing.id })
                {
                    workspaceManager.workspaces[index].isEphemeral = true
                }
                if command.focus == true,
                   let windowStatesManager,
                   let existingWindow = windowStatesManager.findWindowState(showing: existing.id)
                {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    existingWindow.focusWindowIfPossible()
                    return .terminal(.completed(workspaceID: existing.id))
                }
                targetWorkspace = existing
            } else {
                targetWorkspace = workspaceManager.createWorkspace(
                    name: workspaceName,
                    repoPaths: [],
                    ephemeral: command.ephemeral == true || command.persist == false
                )
            }

            let switchResult = await workspaceManager.requestWorkspaceSwitch(
                to: targetWorkspace,
                saveState: true
            )
            if let interruption = commandInterruptionResult() {
                return .terminal(interruption)
            }
            switch switchResult {
            case .switched:
                break
            case .cancelled:
                return .terminal(.cancelled)
            case .blocked:
                return .terminal(.failed(.workspaceSwitchBlocked))
            }
        }

        guard workspaceManager.activeWorkspace != nil else {
            return .terminal(.failed(.workspaceUnavailable))
        }
        return await applyRemainingPayload(command)
    }

    func applyStoredPromptIfNeeded(_ command: AppCommand) -> Bool {
        guard let prompt = command.newPrompt else { return true }
        let result = promptManager.addStoredPrompt(
            title: prompt.title,
            content: prompt.content
        )
        switch result {
        case let .created(stored):
            promptManager.selectNewPrompt(stored)
            return true
        case .persistenceFailed:
            presentStoredPromptCommandPersistenceFailure()
            return false
        }
    }

    func applyRemainingPayload(
        _ command: AppCommand
    ) async -> CommandHandlingOutcome {
        if !command.fileList.isEmpty {
            await workspaceFilesViewModel.selectFiles(withPaths: command.fileList)
            if let interruption = commandInterruptionResult() {
                return .terminal(interruption)
            }
        }

        if let prompt = command.promptText, !prompt.isEmpty {
            promptManager.promptText = prompt
        }
        if command.focus == true {
            NSApplication.shared.activate(ignoringOtherApps: true)
            focusWindowIfPossible()
        }
        return .terminal(.completed(workspaceID: workspaceManager.activeWorkspaceID))
    }

    func presentStoredPromptCommandPersistenceFailure() {
        let alert = NSAlert()
        alert.messageText = "Stored Prompt Could Not Be Saved"
        alert.informativeText = "The command was stopped because the stored prompt could not be written."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        if let nsWindow, nsWindow.attachedSheet == nil {
            alert.beginSheetModal(for: nsWindow)
        } else {
            alert.runModal()
        }
    }

    // Previous helper methods were refactored into the comprehensive handleCommand method
}
