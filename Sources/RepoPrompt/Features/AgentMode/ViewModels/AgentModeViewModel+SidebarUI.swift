import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension AgentModeViewModel {
    func syncSidebarUIState(
        refresh: Bool = false,
        reason: SidebarRefreshReason = .explicit,
        sidebarTabs: [ComposeTabState]? = nil
    ) {
        #if DEBUG
            let syncStartMS = perfRecorder.timestampMSIfEnabled()
            let storeUpdateStartMS = syncStartMS
        #endif
        ui.sessionSidebar.update(
            searchText: sessionSidebarSearchText
        )
        #if DEBUG
            let storeUpdateDurationMS = storeUpdateStartMS.map { perfRecorder.elapsedMS(since: $0) }
            func emitSidebarSync(
                result: String,
                fingerprintDurationMS: Double? = nil,
                fingerprint: AgentSessionSidebarContentFingerprint? = nil,
                fingerprintDelta: AgentSidebarFingerprintDeltaDiagnostics? = nil
            ) {
                guard let syncStartMS else { return }
                var fields: [String: String] = [
                    "currentTabID": perfRecorder.shortID(currentTabID),
                    "fingerprintDuration": fingerprintDurationMS.map { perfRecorder.formatMS($0) } ?? "n/a",
                    "reason": reason.rawValue,
                    "refresh": String(refresh),
                    "result": result,
                    "sessionCount": String(sessions.count),
                    "sessionIndexCount": String(sessionIndex.count),
                    "sortDateCount": String(sessionListSortDates.count),
                    "storeUpdateDuration": storeUpdateDurationMS.map { perfRecorder.formatMS($0) } ?? "n/a",
                    "total": perfRecorder.formatElapsedMS(since: syncStartMS)
                ]
                if let fingerprint {
                    fields["sessionSignatureCount"] = String(fingerprint.sessionSignatures.count)
                    fields["tabMetadataCount"] = String(fingerprint.tabMetadataSignatures.count)
                } else {
                    fields["sessionSignatureCount"] = "n/a"
                    fields["tabMetadataCount"] = String(sidebarTabs?.count ?? sidebarContentFingerprintTabs.count)
                }
                if let fingerprintDelta {
                    fields.merge(fingerprintDelta.eventFields) { _, new in new }
                }
                perfRecorder.event("sidebar.sync", fields: fields)
            }
        #endif
        guard refresh else {
            #if DEBUG
                emitSidebarSync(result: "snapshotOnly")
            #endif
            return
        }

        admitSidebarRestoreCoverageForOwnerWorkspace()
        #if DEBUG
            let fingerprintStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let nextFingerprint = makeSessionSidebarContentFingerprint(for: sidebarTabs)
        #if DEBUG
            let fingerprintDurationMS = fingerprintStartMS.map { perfRecorder.elapsedMS(since: $0) }
            let fingerprintDelta = nextFingerprint.debugDeltaDiagnostics(from: lastSidebarContentFingerprint)
        #endif
        if let previous = lastSidebarContentFingerprint, previous == nextFingerprint {
            #if DEBUG
                perfRecorder.increment("store.sessionSidebar.refreshSkipped")
                var skipFields = ["reason": reason.rawValue]
                skipFields.merge(fingerprintDelta.eventFields) { _, new in new }
                perfRecorder.event(
                    "store.sessionSidebar.refreshSkipped",
                    fields: skipFields
                )
                emitSidebarSync(
                    result: "skippedDuplicate",
                    fingerprintDurationMS: fingerprintDurationMS,
                    fingerprint: nextFingerprint,
                    fingerprintDelta: fingerprintDelta
                )
            #endif
            return
        }
        sidebarWriters.reconcile(nextFingerprint.tabMetadataSignatures, in: self)
        lastSidebarContentFingerprint = nextFingerprint
        #if DEBUG
            var publishFields = ["reason": reason.rawValue]
            publishFields.merge(fingerprintDelta.eventFields) { _, new in new }
            perfRecorder.event(
                "store.sessionSidebar.refreshPublished",
                fields: publishFields
            )
        #endif
        ui.sessionSidebar.refresh()
        #if DEBUG
            emitSidebarSync(
                result: "published",
                fingerprintDurationMS: fingerprintDurationMS,
                fingerprint: nextFingerprint,
                fingerprintDelta: fingerprintDelta
            )
        #endif
    }

    /// Coverage admission precedes row publication (§5.4): new rows of the baseline owner's own
    /// workspace join before the fingerprint, so the revision change invalidates every consuming cache.
    /// Tabs from a lagging outgoing projection are never admitted into the successor's baseline.
    private func admitSidebarRestoreCoverageForOwnerWorkspace() {
        guard let workspaceID = ownerValidatedSidebarRestoreBaseline?.owner.workspaceID else { return }
        if let snapshot = promptManager?.sidebarWorkspaceSnapshot {
            guard snapshot.workspaceID == workspaceID else { return }
            sessionIndexStore.admitSidebarRestoreCoverage(snapshot.composeTabs + snapshot.stashedTabs.map(\.tab))
        } else if let workspace = workspaceManager?.activeWorkspace, workspace.id == workspaceID {
            sessionIndexStore.admitSidebarRestoreCoverage(workspace.composeTabs)
        }
    }

    func setSessionSidebarSearchText(_ text: String) {
        guard sessionSidebarSearchText != text else { return }
        sessionSidebarSearchText = text
    }

    func clearSessionSidebarSearchText() {
        setSessionSidebarSearchText("")
    }

    func handleSidebarSelectionGesture(
        _ gesture: AgentSidebarSelectionGesture,
        identity: AgentSidebarSelectionIdentity,
        renderedOrder: [AgentSidebarSelectionIdentity],
        workspaceID: UUID?
    ) -> AgentSidebarSelectionGestureDisposition {
        guard let workspaceID, workspaceManager?.activeWorkspaceID == workspaceID else { return .ignored }
        return ui.sessionSidebar.handleSelectionGesture(
            gesture,
            identity: identity,
            renderedOrder: renderedOrder,
            workspaceID: workspaceID
        )
    }

    func canPerformDirectSidebarCommand(workspaceID: UUID) -> Bool {
        let selectionState = ui.sessionSidebar.selectionState
        return workspaceManager?.activeWorkspaceID == workspaceID
            && !selectionState.isMutationInFlight
            && !selectionState.showsSelectionPresentation
    }

    /// A menu or drag can outlive the conversation displayed in its row.
    func canPerformDirectSidebarCommand(
        workspaceID: UUID, tabID: UUID, expectedSessionID: UUID?, prompt: PromptViewModel,
        sourceSection: AgentSidebarSectionID? = nil
    ) -> Bool {
        guard canPerformDirectSidebarCommand(workspaceID: workspaceID),
              let workspaceManager, promptManager === prompt, prompt.workspaceManager === workspaceManager,
              let tab = workspaceManager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID),
              workspaceManager.canPresentComposeTab(workspaceID: workspaceID, tabID: tabID),
              tab.activeAgentSessionID == nil || tab.activeAgentSessionID == expectedSessionID,
              boundSessionID(for: tabID) == expectedSessionID
        else { return false }
        guard let sourceSection else { return true }
        switch sourceSection {
        case .pinned: return tab.isPinned && tab.sidebarGroup == nil
        case let .group(name): return tab.sidebarGroup == name
        case .allSessions, .dateBucket: return tab.sidebarGroup == nil && !tab.isPinned
        case .archived, .overseers, .overseenElsewhere: return false
        }
    }

    @discardableResult
    func setSidebarSessionColor(
        _ color: WorkspaceColor?, workspaceID: UUID, tabID: UUID, expectedSessionID: UUID?
    ) -> Bool {
        guard let promptManager, canPerformDirectSidebarCommand(
            workspaceID: workspaceID, tabID: tabID, expectedSessionID: expectedSessionID, prompt: promptManager
        ) else { return false }
        return promptManager.setComposeTabColor(color, for: tabID)
    }

    func performSidebarBulkAction(
        _ action: AgentSidebarBulkActionKind,
        origin: AgentSidebarBulkActionOrigin,
        commandProgressPlacement: AgentSidebarCommandProgressPlacement?,
        targets: SidebarBulkMutationTargets,
        promptManager: PromptViewModel
    ) async {
        let presentationTargets = targets.presentationTargets(for: action)
        guard workspaceManager?.activeWorkspaceID == targets.workspaceID else { return }
        if origin == .command, ui.sessionSidebar.selectionState.showsSelectionPresentation { return }
        guard let token = ui.sessionSidebar.beginBulkAction(
            kind: action,
            origin: origin,
            presentationTargets: presentationTargets,
            commandProgressPlacement: commandProgressPlacement,
            workspaceID: targets.workspaceID
        ) else { return }

        let workspaceID = targets.workspaceID
        let contextIsCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return workspaceManager?.activeWorkspaceID == workspaceID
                && ui.sessionSidebar.isCurrentBulkAction(token: token, workspaceID: targets.workspaceID)
        }
        let onProjectionRemovalCommitted: PromptViewModel.ComposeTabsProjectionRemovalCallback = { [weak self] tabIDs in
            self?.ui.sessionSidebar.retireCommandRowProgress(
                token: token,
                forRemovedTabIDs: tabIDs,
                workspaceID: workspaceID
            )
        }
        var notice: AgentSidebarBulkActionNotice?

        switch action {
        case .delete:
            #if DEBUG
                for tabID in targets.activeDeleteTabIDs {
                    debugBeginSidebarDeleteRequest(
                        tabID: tabID,
                        source: "AgentModeViewModel.performSidebarBulkAction",
                        reason: "bulk_delete"
                    )
                }
            #endif
            let report = await AgentSessionDeletionOrigin.currentTaskLocal.withValue(.userUI) {
                var report = PromptViewModel.ComposeTabMutationReport()
                guard let workspace = workspaceManager?.activeWorkspace else { return report }
                let foregroundID = promptManager.activeComposeTabID
                let foregroundIsCurrent: @MainActor () -> Bool = {
                    contextIsCurrent() && promptManager.activeComposeTabID == foregroundID
                }
                func rejectChangedContext() {
                    guard !report.rejections.contains(where: { $0.reason == .mutationContextChanged && $0.tabID == nil }) else { return }
                    report.rejections.append(.init(kind: .close, reason: .mutationContextChanged, tabID: nil, message: "The workspace or selection changed before removal."))
                }
                var ordinaryIDs = targets.activeDeleteTabIDs
                var missingSessions: [TabSession] = []
                var protectedIDs = Set<UUID>()
                let originalCarriers = Dictionary(
                    workspace.composeTabs.filter { targets.activeDeleteTabIDs.contains($0.id) }.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                // Classify first so an active ghost never selects another admitted deletion target.
                for tabID in targets.activeDeleteTabIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                    guard foregroundIsCurrent() else {
                        rejectChangedContext()
                        return report
                    }
                    guard let carrier = originalCarriers[tabID], let sessionID = carrier.activeAgentSessionID else { continue }
                    let admission = await prepareSidebarDeleteSession(tabID: tabID, sessionID: sessionID, workspace: workspace)
                    guard foregroundIsCurrent() else {
                        rejectChangedContext()
                        return report
                    }
                    switch admission {
                    case .ordinary:
                        break
                    case let .missing(session):
                        ordinaryIDs.remove(tabID)
                        protectedIDs.insert(tabID)
                        missingSessions.append(session)
                    case let .refused(message):
                        ordinaryIDs.remove(tabID)
                        protectedIDs.insert(tabID)
                        report.rejections.append(.init(kind: .close, reason: .requiredSessionPreflight, tabID: tabID, message: message))
                    }
                }

                // One read-only Chat catalog proof per batch, refreshed only if storage changes.
                var chatProof: ChatDataService.SavedChatAbsenceProof?
                var attemptedChatScan = false
                @MainActor
                func removeMissing(_ session: TabSession) async {
                    let tabID = session.tabID
                    guard foregroundIsCurrent() else {
                        rejectChangedContext()
                        return
                    }
                    guard let target = captureUnavailableTabRemoval(for: session),
                          target.carrier.activeAgentSessionID == originalCarriers[tabID]?.activeAgentSessionID
                    else {
                        report.rejections.append(.init(kind: .close, reason: .requiredSessionPreflight, tabID: tabID, message: "The tab changed or has work that would be lost. Review it before removing it."))
                        return
                    }
                    if !attemptedChatScan || chatProof.map({ !ChatDataService.isSavedChatAbsenceProofCurrent($0, workspace: workspace) }) == true {
                        attemptedChatScan = true
                        chatProof = await ChatDataService.savedChatAbsenceProof(workspace: workspace)
                    }
                    guard foregroundIsCurrent() else {
                        rejectChangedContext()
                        return
                    }
                    guard let chatProof else {
                        report.rejections.append(.init(kind: .close, reason: .requiredSessionPreflight, tabID: tabID, message: "The tab changed or has work that would be lost. Review it before removing it."))
                        return
                    }
                    let outcome = await removeUnavailableTab(target, savedChatProof: chatProof, isMutationContextCurrent: foregroundIsCurrent, onProjectionRemovalCommitted: onProjectionRemovalCommitted)
                    switch outcome {
                    case .refused:
                        if !foregroundIsCurrent() {
                            rejectChangedContext()
                        } else {
                            report.rejections.append(.init(kind: .close, reason: .requiredSessionPreflight, tabID: tabID, message: "The tab changed or has work that would be lost. Review it before removing it."))
                        }
                    case .removed:
                        protectedIDs.remove(tabID)
                        report.removedComposeTabIDs.insert(tabID)
                    case .workspaceSaveUnconfirmed:
                        report.removedComposeTabIDs.insert(tabID)
                        report.cleanupIssues.append(.init(tabID: tabID, reason: .close, message: "Workspace persistence could not be confirmed."))
                    }
                }
                for session in missingSessions where session.tabID != foregroundID {
                    guard foregroundIsCurrent() else {
                        rejectChangedContext()
                        return report
                    }
                    await removeMissing(session)
                }
                guard foregroundIsCurrent() else {
                    rejectChangedContext()
                    return report
                }
                if !ordinaryIDs.isEmpty || !targets.archivedDeleteTargets.isEmpty {
                    let ordinaryTargets = ordinaryIDs
                    await report.merge(promptManager.deleteComposeAndStashedTabs(
                        composeTabIDs: ordinaryTargets,
                        archivedTargets: targets.archivedDeleteTargets,
                        protectedComposeTabIDs: protectedIDs,
                        isMutationContextCurrent: {
                            contextIsCurrent() && ordinaryTargets.allSatisfy { tabID in
                                guard let current = self.workspaceManager?.composeTab(with: tabID) else { return true }
                                guard let original = originalCarriers[tabID] else { return false }
                                return current.activeAgentSessionID == original.activeAgentSessionID
                            }
                        },
                        onProjectionRemovalCommitted: onProjectionRemovalCommitted
                    ))
                }
                if let foregroundGhost = missingSessions.first(where: { $0.tabID == foregroundID }) {
                    await removeMissing(foregroundGhost)
                }
                return report
            }
            notice = sidebarBulkActionNotice(for: report, action: action, origin: origin)
        // Pin/unpin/stash share one mutation path with `session_admin` (design §3.4); delete stays
        // human-only and keeps its own path above.
        case .stash:
            let report = await OpenWindowsAgentSessionOrganizer.stashTabs(
                targets.stashTabIDs,
                promptManager: promptManager,
                isMutationContextCurrent: contextIsCurrent,
                onProjectionRemovalCommitted: onProjectionRemovalCommitted
            )
            notice = sidebarBulkActionNotice(for: report, action: action, origin: origin)
        case .pin:
            let report = OpenWindowsAgentSessionOrganizer.setTabsPinned(
                true,
                tabIDs: targets.pinTabIDs,
                promptManager: promptManager,
                isMutationContextCurrent: contextIsCurrent
            )
            if report.contextRejected {
                notice = AgentSidebarBulkActionNotice(
                    severity: .warning,
                    title: "Chats were not pinned",
                    message: origin == .selection
                        ? "The workspace or selected chats changed before the action could be applied."
                        : "The workspace or requested chats changed before the action could be applied."
                )
            }
        case .unpin:
            let report = OpenWindowsAgentSessionOrganizer.setTabsPinned(
                false,
                tabIDs: targets.unpinTabIDs,
                promptManager: promptManager,
                isMutationContextCurrent: contextIsCurrent
            )
            if report.contextRejected {
                notice = AgentSidebarBulkActionNotice(
                    severity: .warning,
                    title: "Chats were not unpinned",
                    message: origin == .selection
                        ? "The workspace or selected chats changed before the action could be applied."
                        : "The workspace or requested chats changed before the action could be applied."
                )
            }
        }
        ui.sessionSidebar.finishBulkAction(
            token: token,
            workspaceID: targets.workspaceID,
            notice: notice
        )
    }

    func sidebarBulkActionNotice(
        for report: PromptViewModel.ComposeTabMutationReport,
        action: AgentSidebarBulkActionKind,
        origin: AgentSidebarBulkActionOrigin
    ) -> AgentSidebarBulkActionNotice? {
        let partialTitle = origin == .selection
            ? "Bulk action partially completed"
            : "Action partially completed"
        let targetDescription = origin == .selection ? "selected" : "requested"
        if let cleanupIssue = report.cleanupIssues.first, !report.rejections.isEmpty {
            return AgentSidebarBulkActionNotice(
                severity: .error,
                title: partialTitle,
                message: "Some chats changed, cleanup failed for \(report.cleanupIssues.count) chat(s), and some \(targetDescription) or related chats were not changed. \(cleanupIssue.message)"
            )
        }
        if let cleanupIssue = report.cleanupIssues.first {
            return AgentSidebarBulkActionNotice(
                severity: .error,
                title: "Some chat cleanup failed",
                message: "The sidebar was updated, but cleanup failed for \(report.cleanupIssues.count) chat(s). \(cleanupIssue.message)"
            )
        }
        if report.didMutateProjection, !report.rejections.isEmpty {
            return AgentSidebarBulkActionNotice(
                severity: .warning,
                title: partialTitle,
                message: "Some chats changed, but some \(targetDescription) or related chats were rejected before mutation."
            )
        }
        if let rejection = report.rejections.first {
            return AgentSidebarBulkActionNotice(
                severity: .warning,
                title: "No chats were changed",
                message: rejection.message
            )
        }
        if !report.didMutateProjection, !report.noOpReasons.isEmpty {
            return AgentSidebarBulkActionNotice(
                severity: .information,
                title: "No chats were changed",
                message: "The \(targetDescription) chats no longer matched the \(action.rawValue) action."
            )
        }
        return nil
    }

    func sidebarSearchBinding() -> Binding<String> {
        Binding(
            get: { [weak self] in self?.ui.sessionSidebar.snapshot.searchText ?? "" },
            set: { [weak self] text in self?.setSessionSidebarSearchText(text) }
        )
    }

    enum SidebarCollapseAllState: Equatable {
        /// Nothing in the current view can fold. The control stays in place, dimmed.
        case unavailable
        case canCollapse
        case canExpand
    }

    func sidebarCollapseAllState(
        for tabs: [ComposeTabState],
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource: String? = nil
    ) -> SidebarCollapseAllState {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let source = diagnosticSource ?? "unknown"
        let trimmedSearch = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let keys: [AgentSidebarThreadKey]
        let state: SidebarCollapseAllState
        let restorePresentation = sidebarRestorePresentationKey
        if restorePresentation.isOwnerPending || restorePresentation.baselineRevision != nil {
            // Flat restore/owner pending: no thread tree is shown, so collapse-all is unavailable
            // rather than reporting a misleading all-collapsed state (§5.6).
            keys = []
            state = .unavailable
        } else if trimmedSearch.isEmpty {
            keys = collapsibleSidebarThreadKeys(
                for: tabs,
                currentTabID: currentTabID,
                searchText: searchText,
                diagnosticSource: source
            )
            if keys.isEmpty {
                state = .unavailable
            } else {
                let collapsedThreadKeys = effectiveCollapsedSidebarThreadKeys(
                    in: sidebarSessions(for: tabs),
                    searchText: searchText
                )
                let allCollapsed = keys.allSatisfy { collapsedThreadKeys.contains($0) }
                state = allCollapsed ? .canExpand : .canCollapse
            }
        } else {
            keys = []
            state = .unavailable
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.collapseAllState",
                startMS: startMS,
                fields: [
                    "currentTabID": perfRecorder.shortID(currentTabID),
                    "keyCount": String(keys.count),
                    "searchActive": String(!trimmedSearch.isEmpty),
                    "source": source,
                    "state": String(describing: state)
                ]
            )
        #endif
        return state
    }

    func collapseAllSidebarThreads(for tabs: [ComposeTabState], currentTabID: UUID?) {
        let keys = collapsibleSidebarThreadKeys(
            for: tabs,
            currentTabID: currentTabID,
            searchText: ui.sessionSidebar.snapshot.searchText,
            diagnosticSource: "collapseAllButton.applyCollapse"
        )
        for key in keys {
            ui.sessionSidebar.setThreadCollapsed(true, for: key)
        }
    }

    func expandAllSidebarThreads(for tabs: [ComposeTabState], currentTabID: UUID?) {
        let keys = collapsibleSidebarThreadKeys(
            for: tabs,
            currentTabID: currentTabID,
            searchText: "",
            diagnosticSource: "collapseAllButton.applyExpand"
        )
        ui.sessionSidebar.expandAllSidebarThreads(eligibleKeys: keys)
    }

    func requestSidebarThreadDisclosureToggle(for row: SidebarSession) {
        guard row.hasThreadChildren, let key = row.threadKey else { return }
        ui.sessionSidebar.setThreadCollapsed(!row.isThreadCollapsed, for: key)
    }

    // MARK: - Sidebar run-state attention

    //
    // SEARCH-HELPER: Sidebar, Attention, UnseenBadge, RunState, Completed,
    // Failed, Waiting, BackgroundRun
    //
    // Flow:
    // 1. Provider coordinators (Claude / Codex / headless ACP / cancel path)
    //    mutate `session.runState` and then call `requestUIRefresh(tabID:)`
    //    or `updateBindingsFromSession(_:)`. That makes the run-state
    //    transition visible to the sidebar.
    // 2. `observeSidebarRunStateTransition(for:)` is invoked from those central
    //    routing points. It compares the session's new state against the last
    //    observed state in `sidebarObservedRunStateByTabID` and marks unseen
    //    attention on `AgentSessionSidebarUIStore` when the new state is
    //    attention-eligible AND the tab is not the current tab.
    // 3. Interaction paths — `onTabChanged(_:)`, `setAgentRunActive(_:isActive:true)`,
    //    and the row hover "dismiss" action — call
    //    `acknowledgeSidebarRunAttention(tabID:)` to clear the badge.
    // 4. Tab close / stash cleanup calls `cleanupSidebarRunAttention(tabIDs:)`
    //    so we don't keep stale entries for tabs that no longer exist.

    func observeSidebarRunStateTransition(for session: TabSession) {
        let tabID = session.tabID
        let newState = session.runState
        let oldState = sidebarObservedRunStateByTabID[tabID]
        guard oldState != newState else { return }

        // Seed on first observation so restored persisted sessions don't show
        // an unseen badge just because we're seeing their run state for the
        // first time this VM's lifetime.
        guard oldState != nil else {
            sidebarObservedRunStateByTabID[tabID] = newState
            return
        }

        sidebarObservedRunStateByTabID[tabID] = newState

        sidebarWriters.updateAttention(tabID: tabID, state: newState, in: self)
        syncSidebarUIState(refresh: true, reason: .runState)
    }

    /// Clear unseen-run-state attention for the given tab, typically because
    /// the user has opened/selected/resumed it or explicitly dismissed the
    /// badge. Safe to call for tabs without an active badge.
    func acknowledgeSidebarRunAttention(tabID: UUID) {
        _ = ui.sessionSidebar.clearRunStateAttention(tabID: tabID)
    }

    /// User-initiated dismissal from the row hover action. Behaves the same as
    /// acknowledging on selection but exists as a distinct entry point so
    /// future UI callers (and diagnostics) can distinguish intentional
    /// dismissal from incidental selection.
    func dismissSidebarRunAttention(tabID: UUID) {
        _ = ui.sessionSidebar.clearRunStateAttention(tabID: tabID)
    }

    /// Remove observed-state entries and pending attention badges for tabs
    /// that were removed. Called from `handleComposeTabsDidRemove(...)`.
    func cleanupSidebarRunAttention(tabIDs: Set<UUID>) {
        guard !tabIDs.isEmpty else { return }
        for tabID in tabIDs {
            sidebarObservedRunStateByTabID.removeValue(forKey: tabID)
        }
        _ = ui.sessionSidebar.clearRunStateAttention(for: tabIDs)
    }

    static func sidebarArrayBufferAddress(_ array: [some Any]) -> UnsafeRawPointer? {
        guard !array.isEmpty else { return nil }
        return array.withUnsafeBufferPointer { $0.baseAddress.map(UnsafeRawPointer.init) }
    }

    func allocateSidebarTabSignatureRevision() -> UInt64 {
        let revision = nextSidebarTabSignatureRevision
        nextSidebarTabSignatureRevision &+= 1
        return revision
    }

    /// Captures the compact compose-tab metadata that can affect sidebar rows.
    /// This is the shared authority for refresh fingerprints and projection caches.
    func makeSessionSidebarTabMetadataSignature(
        for tab: ComposeTabState,
        order: Int,
        foreignWriters: [AgentSidebarWriterObserver.ForeignWriterKey: AgentSidebarWriterObserver.Status]
    ) -> AgentSessionSidebarTabMetadataSignature {
        let foreignWriter: AgentSidebarWriterObserver.Status? = if !foreignWriters.isEmpty,
                                                                   let sessionID = tab.activeAgentSessionID
        {
            foreignWriters[AgentSidebarWriterObserver.ForeignWriterKey(tabID: tab.id, sessionID: sessionID)]
        } else {
            nil
        }
        return AgentSessionSidebarTabMetadataSignature(
            tabID: tab.id,
            foreignWriter: foreignWriter,
            order: order,
            normalizedName: AgentSessionRestoreSupport.normalizedSessionTitle(tab.name),
            activeAgentSessionID: tab.activeAgentSessionID,
            isPinned: tab.isPinned,
            pinnedOrder: tab.pinnedOrder,
            sidebarGroup: tab.sidebarGroup,
            sidebarGroupOrder: tab.sidebarGroupOrder,
            sidebarGroupItemOrder: tab.sidebarGroupItemOrder,
            color: tab.color,
            lastModified: tab.lastModified
        )
    }

    private static let emptyComposeTabSignaturesBox =
        SidebarSignatureBox<AgentSessionSidebarTabMetadataSignature>(revision: 0, elements: [])

    func memoizedComposeTabMetadataSignatures(
        for tabs: [ComposeTabState],
        precomputedForeignWriters: [AgentSidebarWriterObserver.ForeignWriterKey: AgentSidebarWriterObserver.Status]? = nil
    ) -> SidebarComposeTabSignaturesMemo {
        // Empty input never evicts the retained non-empty workspace tab memo.
        if tabs.isEmpty {
            return SidebarComposeTabSignaturesMemo(
                retainedTabs: [],
                bufferAddress: nil,
                count: 0,
                foreignWriters: [:],
                box: Self.emptyComposeTabSignaturesBox,
                unboundDraftCandidates: []
            )
        }
        let foreignWriters = precomputedForeignWriters ?? sidebarWriters.resolvedForeignWriters(in: self)
        let bufferAddress = Self.sidebarArrayBufferAddress(tabs)
        let count = tabs.count
        if let cached = sidebarComposeTabSignaturesMemo,
           cached.count == count,
           cached.bufferAddress == bufferAddress,
           cached.foreignWriters == foreignWriters
        {
            return cached
        }

        var signatures: [AgentSessionSidebarTabMetadataSignature] = []
        signatures.reserveCapacity(count)
        var unboundDraftCandidates: [(id: UUID, isForegroundAgentDraft: Bool)] = []
        for (index, tab) in tabs.enumerated() {
            signatures.append(
                makeSessionSidebarTabMetadataSignature(
                    for: tab,
                    order: index,
                    foreignWriters: foreignWriters
                )
            )
            if tab.activeAgentSessionID == nil {
                unboundDraftCandidates.append((id: tab.id, isForegroundAgentDraft: tab.isForegroundAgentDraft))
            }
        }
        #if DEBUG
            test_sidebarComposeTabSignatureRecomputeCount &+= 1
        #endif
        let box: SidebarSignatureBox<AgentSessionSidebarTabMetadataSignature> = if let cached = sidebarComposeTabSignaturesMemo,
                                                                                   cached.signatures == signatures
        {
            cached.box
        } else {
            SidebarSignatureBox(revision: allocateSidebarTabSignatureRevision(), elements: signatures)
        }
        let memo = SidebarComposeTabSignaturesMemo(
            retainedTabs: tabs,
            bufferAddress: bufferAddress,
            count: count,
            foreignWriters: foreignWriters,
            box: box,
            unboundDraftCandidates: unboundDraftCandidates
        )
        sidebarComposeTabSignaturesMemo = memo
        return memo
    }

    func makeSessionSidebarTabMetadataSignatures(
        for tabs: [ComposeTabState]
    ) -> [AgentSessionSidebarTabMetadataSignature] {
        memoizedComposeTabMetadataSignatures(for: tabs).signatures
    }

    /// Captures the current VM-level sidebar inputs (compose tab titles/metadata,
    /// sessions, sessionIndex, sort dates, badges, tree state, current tab, etc.)
    /// into a value-type fingerprint. Snapshotting every `TabSession` into
    /// `AgentSessionSidebarTabSignature` keeps the fingerprint equatable and
    /// independent of class identity.
    func makeSessionSidebarContentFingerprint(for sidebarTabs: [ComposeTabState]? = nil) -> AgentSessionSidebarContentFingerprint {
        let tabs = sidebarTabs ?? sidebarContentFingerprintTabs
        let tabMetadataSignatures = makeSessionSidebarTabMetadataSignatures(for: tabs)
        let signatures: [AgentSessionSidebarTabSignature] = sessions
            .keys
            .sorted { $0.uuidString < $1.uuidString }
            .compactMap { tabID -> AgentSessionSidebarTabSignature? in
                guard let session = sessions[tabID] else { return nil }
                return AgentSessionSidebarTabSignature(
                    tabID: session.tabID,
                    activeAgentSessionID: session.activeAgentSessionID,
                    parentSessionID: session.parentSessionID,
                    hasLoadedPersistedState: session.hasLoadedPersistedState,
                    itemsIsEmpty: session.items.isEmpty,
                    transcriptTurnsIsEmpty: session.transcript.turns.isEmpty,
                    runState: session.runState,
                    lastActivityAt: session.lastActivityAt,
                    lastUserMessageAt: session.lastUserMessageAt,
                    worktreeBindingSummaries: session.worktreeBindings.worktreeBindingSummaries,
                    worktreeMergeAttention: AgentWorktreeMergeBlockerSelector.sidebarAttention(
                        in: session.worktreeMergeOperations
                    ),
                    isUnsentForegroundDraft: session.localConversationOrigin == .foregroundDraft
                )
            }
        return AgentSessionSidebarContentFingerprint(
            sessionListCacheReady: ownerValidatedSessionListCacheReady,
            tabsWithActiveAgentRun: tabsWithActiveAgentRun,
            mcpControlledTabIDs: mcpControlledTabIDs,
            tabMetadataSignatures: tabMetadataSignatures,
            sessionSignatures: signatures,
            sessionIndex: ownerValidatedSessionIndex,
            sessionListSortDates: ownerValidatedSessionListSortDates,
            sidebarRestorePresentation: sidebarRestorePresentationKey
        )
    }
}

#if DEBUG
    struct AgentSidebarFingerprintDeltaDiagnostics: Equatable {
        let categories: [String]
        let changedSessionSignatureCount: Int
        let changedSessionLastActivityCount: Int
        let changedSessionLastUserMessageCount: Int
        let changedSessionRunStateCount: Int
        let changedTabMetadataCount: Int
        let changedTabLastModifiedCount: Int
        let changedTabNameCount: Int
        let sessionIndexChanged: Bool
        let sortDatesChanged: Bool

        var eventFields: [String: String] {
            [
                "fingerprintDeltaCategories": categories.joined(separator: ","),
                "fingerprintChangedSessionSignatures": String(changedSessionSignatureCount),
                "fingerprintChangedSessionLastActivity": String(changedSessionLastActivityCount),
                "fingerprintChangedSessionLastUserMessage": String(changedSessionLastUserMessageCount),
                "fingerprintChangedSessionRunState": String(changedSessionRunStateCount),
                "fingerprintChangedTabMetadata": String(changedTabMetadataCount),
                "fingerprintChangedTabLastModified": String(changedTabLastModifiedCount),
                "fingerprintChangedTabName": String(changedTabNameCount),
                "fingerprintSessionIndexChanged": String(sessionIndexChanged),
                "fingerprintSortDatesChanged": String(sortDatesChanged)
            ]
        }
    }

    extension AgentModeViewModel.AgentSessionSidebarContentFingerprint {
        func debugDeltaDiagnostics(
            from previous: AgentModeViewModel.AgentSessionSidebarContentFingerprint?
        ) -> AgentSidebarFingerprintDeltaDiagnostics {
            guard let previous else { return Self.makeDebugDelta(categories: ["initial"]) }
            guard previous != self else { return Self.makeDebugDelta(categories: ["none"]) }

            var categories = Set<String>()
            if previous.sessionListCacheReady != sessionListCacheReady { categories.insert("sessionListCacheReady") }
            if previous.tabsWithActiveAgentRun != tabsWithActiveAgentRun { categories.insert("tabsWithActiveAgentRun") }
            if previous.mcpControlledTabIDs != mcpControlledTabIDs { categories.insert("mcpControlledTabIDs") }
            if previous.sidebarRestorePresentation != sidebarRestorePresentation { categories.insert("sidebarRestorePresentation") }

            let tabChanges = debugTabMetadataChanges(from: previous, categories: &categories)
            let sessionChanges = debugSessionSignatureChanges(from: previous, categories: &categories)
            let sessionIndexChanged = previous.sessionIndex != sessionIndex
            let sortDatesChanged = previous.sessionListSortDates != sessionListSortDates
            if sessionIndexChanged { categories.insert("sessionIndex") }
            if sortDatesChanged { categories.insert("sessionListSortDates") }

            return AgentSidebarFingerprintDeltaDiagnostics(
                categories: Self.orderedCategories(from: categories),
                changedSessionSignatureCount: sessionChanges.changedSignatureCount,
                changedSessionLastActivityCount: sessionChanges.changedLastActivityCount,
                changedSessionLastUserMessageCount: sessionChanges.changedLastUserMessageCount,
                changedSessionRunStateCount: sessionChanges.changedRunStateCount,
                changedTabMetadataCount: tabChanges.changedMetadataCount,
                changedTabLastModifiedCount: tabChanges.changedLastModifiedCount,
                changedTabNameCount: tabChanges.changedNameCount,
                sessionIndexChanged: sessionIndexChanged,
                sortDatesChanged: sortDatesChanged
            )
        }

        private struct DebugTabMetadataChanges {
            var changedMetadataCount = 0
            var changedLastModifiedCount = 0
            var changedNameCount = 0
        }

        private struct DebugSessionSignatureChanges {
            var changedSignatureCount = 0
            var changedLastActivityCount = 0
            var changedLastUserMessageCount = 0
            var changedRunStateCount = 0
        }

        private static func makeDebugDelta(categories: [String]) -> AgentSidebarFingerprintDeltaDiagnostics {
            AgentSidebarFingerprintDeltaDiagnostics(
                categories: categories,
                changedSessionSignatureCount: 0,
                changedSessionLastActivityCount: 0,
                changedSessionLastUserMessageCount: 0,
                changedSessionRunStateCount: 0,
                changedTabMetadataCount: 0,
                changedTabLastModifiedCount: 0,
                changedTabNameCount: 0,
                sessionIndexChanged: false,
                sortDatesChanged: false
            )
        }

        private func debugTabMetadataChanges(
            from previous: AgentModeViewModel.AgentSessionSidebarContentFingerprint,
            categories: inout Set<String>
        ) -> DebugTabMetadataChanges {
            var changes = DebugTabMetadataChanges()
            if previous.tabMetadataSignatures.count != tabMetadataSignatures.count { categories.insert("tabMetadata.count") }
            if previous.tabMetadataSignatures.map(\.tabID) != tabMetadataSignatures.map(\.tabID) { categories.insert("tabMetadata.order") }

            let previousByID = Dictionary(uniqueKeysWithValues: previous.tabMetadataSignatures.map { ($0.tabID, $0) })
            let currentByID = Dictionary(uniqueKeysWithValues: tabMetadataSignatures.map { ($0.tabID, $0) })
            for tabID in Set(previousByID.keys).union(currentByID.keys) {
                guard let previousTab = previousByID[tabID], let currentTab = currentByID[tabID] else {
                    changes.changedMetadataCount += 1
                    continue
                }
                var changed = false
                if previousTab.order != currentTab.order { categories.insert("tabMetadata.order")
                    changed = true
                }
                if previousTab.normalizedName != currentTab.normalizedName {
                    categories.insert("tabMetadata.name")
                    changes.changedNameCount += 1
                    changed = true
                }
                if previousTab.activeAgentSessionID != currentTab.activeAgentSessionID { categories.insert("tabMetadata.activeAgentSessionID")
                    changed = true
                }
                if previousTab.isPinned != currentTab.isPinned { categories.insert("tabMetadata.isPinned")
                    changed = true
                }
                if previousTab.pinnedOrder != currentTab.pinnedOrder { categories.insert("tabMetadata.pinnedOrder")
                    changed = true
                }
                if previousTab.sidebarGroup != currentTab.sidebarGroup
                    || previousTab.sidebarGroupOrder != currentTab.sidebarGroupOrder
                    || previousTab.sidebarGroupItemOrder != currentTab.sidebarGroupItemOrder
                {
                    categories.insert("tabMetadata.sidebarGroup")
                    changed = true
                }
                if previousTab.color != currentTab.color {
                    categories.insert("tabMetadata.color")
                    changed = true
                }
                if previousTab.lastModified != currentTab.lastModified {
                    categories.insert("tabMetadata.lastModified")
                    changes.changedLastModifiedCount += 1
                    changed = true
                }
                if changed { changes.changedMetadataCount += 1 }
            }
            return changes
        }

        private func debugSessionSignatureChanges(
            from previous: AgentModeViewModel.AgentSessionSidebarContentFingerprint,
            categories: inout Set<String>
        ) -> DebugSessionSignatureChanges {
            var changes = DebugSessionSignatureChanges()
            if previous.sessionSignatures.count != sessionSignatures.count { categories.insert("session.count") }

            let previousByID = Dictionary(uniqueKeysWithValues: previous.sessionSignatures.map { ($0.tabID, $0) })
            let currentByID = Dictionary(uniqueKeysWithValues: sessionSignatures.map { ($0.tabID, $0) })
            for tabID in Set(previousByID.keys).union(currentByID.keys) {
                guard let previousSession = previousByID[tabID], let currentSession = currentByID[tabID] else {
                    changes.changedSignatureCount += 1
                    continue
                }
                var changed = false
                if previousSession.activeAgentSessionID != currentSession.activeAgentSessionID { categories.insert("session.activeAgentSessionID")
                    changed = true
                }
                if previousSession.isUnsentForegroundDraft != currentSession.isUnsentForegroundDraft {
                    categories.insert("session.isUnsentForegroundDraft")
                    changed = true
                }
                if previousSession.parentSessionID != currentSession.parentSessionID { categories.insert("session.parentSessionID")
                    changed = true
                }
                if previousSession.hasLoadedPersistedState != currentSession.hasLoadedPersistedState { categories.insert("session.hasLoadedPersistedState")
                    changed = true
                }
                if previousSession.itemsIsEmpty != currentSession.itemsIsEmpty { categories.insert("session.itemsIsEmpty")
                    changed = true
                }
                if previousSession.transcriptTurnsIsEmpty != currentSession.transcriptTurnsIsEmpty {
                    categories.insert("session.transcriptTurnsIsEmpty")
                    changed = true
                }
                if previousSession.runState != currentSession.runState {
                    categories.insert("session.runState")
                    changes.changedRunStateCount += 1
                    changed = true
                }
                if previousSession.lastActivityAt != currentSession.lastActivityAt {
                    categories.insert("session.lastActivityAt")
                    changes.changedLastActivityCount += 1
                    changed = true
                }
                if previousSession.lastUserMessageAt != currentSession.lastUserMessageAt {
                    categories.insert("session.lastUserMessageAt")
                    changes.changedLastUserMessageCount += 1
                    changed = true
                }
                if changed { changes.changedSignatureCount += 1 }
            }
            return changes
        }

        private static func orderedCategories(from categories: Set<String>) -> [String] {
            let preferredOrder = [
                "sessionListCacheReady", "tabsWithActiveAgentRun", "mcpControlledTabIDs",
                "tabMetadata.count", "tabMetadata.order", "tabMetadata.name", "tabMetadata.activeAgentSessionID",
                "tabMetadata.isPinned", "tabMetadata.lastModified", "session.count", "session.activeAgentSessionID",
                "session.parentSessionID", "session.hasLoadedPersistedState", "session.itemsIsEmpty",
                "session.transcriptTurnsIsEmpty", "session.runState",
                "session.lastActivityAt", "session.lastUserMessageAt", "sessionIndex", "sessionListSortDates",
                "sidebarRestorePresentation"
            ]
            return preferredOrder.filter(categories.contains) + categories.subtracting(preferredOrder).sorted()
        }
    }
#endif
