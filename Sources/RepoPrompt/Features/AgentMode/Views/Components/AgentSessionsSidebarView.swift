import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptVCS
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Sessions Sidebar

@MainActor
enum AgentSidebarCreatorNavigation {
    nonisolated static func uniqueRoute(
        for creatorSessionID: UUID,
        candidates: [AgentSessionDeepLinkRoute]
    ) -> AgentSessionDeepLinkRoute? {
        let matches = candidates.filter { $0.sessionID == creatorSessionID }
        guard let first = matches.first,
              matches.allSatisfy({ $0.workspaceID == first.workspaceID && $0.tabID == first.tabID })
        else { return nil }
        return first
    }

    static func openIfAvailable(_ creatorSessionID: UUID) async {
        let candidates = WindowStatesManager.shared.allWindows
            .filter { !$0.isClosing }
            .flatMap { window -> [AgentSessionDeepLinkRoute] in
                AgentNavigationHUDSnapshotBuilder.currentWindowSnapshot(windowState: window)
                    .items.compactMap { item in
                        guard item.sessionID == creatorSessionID else { return nil }
                        return AgentSessionDeepLinkRoute(
                            windowID: item.windowID,
                            workspaceID: item.workspaceID,
                            tabID: item.tabID,
                            sessionID: creatorSessionID
                        )
                    }
            }
        guard let route = uniqueRoute(for: creatorSessionID, candidates: candidates) else { return }
        _ = await AppDeepLinkRouter.shared.route(agentSession: route, canReadRunningTranscript: true)
    }
}

struct AgentModeSessionsSidebarView: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    let rootsStore: AgentWorkspaceRootsSidebarStore
    let agentModeVM: AgentModeViewModel
    let sidebarUI: AgentSessionSidebarUIStore
    /// Plain `let` — collapse-all tab observation lives in `AgentSidebarCollapseAllToolbarButton`
    /// so unrelated `PromptViewModel` publishes never invalidate the sidebar container.
    let promptManager: PromptViewModel
    /// Plain `let` — this view only forwards the reference into the workspace
    /// roots section; it does not read any published state. Observing would
    /// invalidate the entire sessions sidebar on unrelated API settings
    /// changes (model lists, connection state, etc.).
    let apiSettingsVM: APISettingsViewModel
    let currentTabID: UUID?
    let activeWorkspaceID: UUID?
    let onManageWorkspaces: () -> Void
    let onNewSession: () -> Void
    /// Remembered per window; mirrored into the sidebar store, which owns filtering, sorting, and collapse.
    @SceneStorage("agentModeSidebarTab") private var storedSidebarTab = AgentSidebarTab.all.rawValue
    @SceneStorage("agentModeSidebarSortMode") private var storedSortMode = AgentSidebarSortMode.recentActivity.rawValue
    @SceneStorage("agentModeSidebarSortReversed") private var storedSortReversed = false
    @SceneStorage("agentModeSidebarCollapsedSections") private var storedCollapsedSections = AgentSidebarSectionID.encodeStorage([.archived])
    @State private var sectionMenu = AgentSidebarSectionMenu()
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    /// Worktree indicators for the active session, keyed by logical
    /// workspace-root path. Drives the `WT <label>` capsules on bound root
    /// rows. Empty when there is no active tab or it has no worktree bindings.
    private var worktreeIndicatorsByLogicalRootPath: [String: AgentWorktreeIndicator] {
        guard let currentTabID else { return [:] }
        return agentModeVM.worktreeIndicatorsByLogicalRootPath(forTabID: currentTabID)
    }

    /// Worktree merge attentions for the active session, keyed by logical
    /// workspace-root path. Drives the `MERGE → <target>` capsules on bound
    /// root rows. Empty when there is no active tab or no live merge.
    private var worktreeMergeAttentionsByLogicalRootPath: [String: AgentWorktreeMergeAttention] {
        guard let currentTabID else { return [:] }
        return agentModeVM.worktreeMergeAttentionsByLogicalRootPath(forTabID: currentTabID)
    }

    var body: some View {
        #if DEBUG
            let _ = recordBodyMetric()
        #endif
        VStack(spacing: 0) {
            sidebarHeader

            AgentModeSessionsListView(
                agentModeVM: agentModeVM,
                sidebarUI: sidebarUI,
                promptManager: promptManager,
                currentTabID: currentTabID,
                activeWorkspaceID: activeWorkspaceID
            )
            .equatable()
            .onPreferenceChange(AgentSidebarSectionMenuKey.self) { sectionMenu = $0 }

            // Always-visible workspace roots section at bottom
            AgentWorkspaceRootsSectionView(
                rootsStore: rootsStore,
                promptManager: promptManager,
                apiSettingsVM: apiSettingsVM,
                onManageWorkspaces: onManageWorkspaces,
                worktreeIndicatorsByLogicalRootPath: worktreeIndicatorsByLogicalRootPath,
                worktreeMergeAttentionsByLogicalRootPath: worktreeMergeAttentionsByLogicalRootPath,
                branchSwitchActions: AgentWorkspaceBranchSwitchActions(
                    loadOptions: { row in
                        try await promptManager.gitViewModel.loadGitBranchSwitchOptions(forRootPath: row.fullPath)
                    },
                    preflight: { row, branchName in
                        try await promptManager.gitViewModel.preflightGitBranchSwitch(
                            branchName: branchName,
                            forRootPath: row.fullPath
                        )
                    },
                    switchBranch: { row, preflight in
                        try await agentModeVM.switchGitBranchFromWorkspaceRoot(
                            row,
                            preflight: preflight,
                            gitViewModel: promptManager.gitViewModel,
                            currentTabID: currentTabID
                        )
                    },
                    isAgentRunActive: {
                        agentModeVM.isAgentRunActive(tabID: currentTabID)
                    }
                )
            )
        }
        // The titlebar accessory owns the toggle, beside the traffic lights.
        .toolbar(removing: .sidebarToggle)
        .toolbar { titlebarActions }
    }

    /// Tabs choose the dataset; search and quick-sort, directly above the results, narrow and order it.
    private var sidebarHeader: some View {
        let metrics = AgentSidebarMetrics(preset: fontPreset)
        return VStack(spacing: metrics.controlSpacing) {
            AgentSidebarTabStrip(selection: sidebarUI.snapshot.sidebarTab, metrics: metrics) { selected in
                storedSidebarTab = selected.rawValue
                agentModeVM.ui.sessionSidebar.setSidebarTab(selected)
            }
            HStack(spacing: 6) {
                AgentSidebarSearchField(
                    text: agentModeVM.sidebarSearchBinding(),
                    placeholder: sidebarUI.snapshot.sidebarTab.searchPlaceholder,
                    metrics: metrics
                )
                AgentSidebarSortHeaderButton(
                    agentModeVM: agentModeVM,
                    sidebarUI: sidebarUI,
                    promptManager: promptManager,
                    activeWorkspaceID: activeWorkspaceID,
                    sectionMenu: sectionMenu,
                    metrics: metrics
                )
            }
        }
        .padding(.horizontal, metrics.gutter)
        .padding(.top, metrics.topInset)
        .padding(.bottom, metrics.bottomInset)
        .onAppear {
            let tab = AgentSidebarTab(rawValue: storedSidebarTab) ?? .all
            if tab != sidebarUI.snapshot.sidebarTab {
                agentModeVM.ui.sessionSidebar.setSidebarTab(tab)
            }
            let mode = AgentSidebarSortMode(rawValue: storedSortMode) ?? .recentActivity
            let sortConfig = AgentSidebarSortConfiguration(mode: mode, isReversed: storedSortReversed)
            if sortConfig != sidebarUI.snapshot.sortConfig {
                agentModeVM.ui.sessionSidebar.setSortConfig(sortConfig)
            }
            let collapsed = AgentSidebarSectionID.decodeStorage(storedCollapsedSections)
            if collapsed != sidebarUI.snapshot.collapsedSections {
                agentModeVM.ui.sessionSidebar.setCollapsedSections(collapsed)
            }
        }
        .onChange(of: sidebarUI.snapshot.sortConfig) { _, next in
            storedSortMode = next.mode.rawValue
            storedSortReversed = next.effectiveIsReversed
        }
        .onChange(of: sidebarUI.snapshot.collapsedSections) { _, next in
            storedCollapsedSections = AgentSidebarSectionID.encodeStorage(next)
        }
    }

    @ToolbarContentBuilder
    private var titlebarActions: some ToolbarContent {
        if #available(macOS 26.0, *) {
            titlebarActionsGroup.sharedBackgroundVisibility(.hidden)
        } else {
            titlebarActionsGroup
        }
    }

    @ToolbarContentBuilder
    private var titlebarActionsGroup: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            AgentSidebarCollapseAllToolbarButton(
                agentModeVM: agentModeVM,
                sidebarUI: sidebarUI,
                promptManager: promptManager,
                currentTabID: currentTabID
            )
            AgentModeTitlebarNewSessionButton(action: onNewSession)
        }
    }

    #if DEBUG
        private func recordBodyMetric() {
            perfRecorder.increment("ui.body.agentSessionsSidebar")
        }
    #endif
}

@MainActor
private struct AgentSidebarCollapseAllToolbarButton: View {
    let agentModeVM: AgentModeViewModel
    let sidebarUI: AgentSessionSidebarUIStore
    let promptManager: PromptViewModel
    let currentTabID: UUID?

    var body: some View {
        let searchText = sidebarUI.snapshot.searchText
        AgentSidebarCollapseAllButton(
            state: agentModeVM.sidebarCollapseAllState(
                for: promptManager.currentComposeTabs,
                currentTabID: currentTabID,
                searchText: searchText,
                diagnosticSource: "collapseAllButton.body"
            ),
            tab: sidebarUI.snapshot.sidebarTab,
            isSearching: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            action: toggleAllThreads
        )
    }

    private func toggleAllThreads() {
        let tabs = promptManager.currentComposeTabs
        withAnimation(.easeInOut(duration: 0.15)) {
            switch agentModeVM.sidebarCollapseAllState(
                for: tabs,
                currentTabID: currentTabID,
                searchText: sidebarUI.snapshot.searchText,
                diagnosticSource: "collapseAllButton.action"
            ) {
            case .canCollapse:
                agentModeVM.collapseAllSidebarThreads(for: tabs, currentTabID: currentTabID)
            case .canExpand:
                agentModeVM.expandAllSidebarThreads(for: tabs, currentTabID: currentTabID)
            case .unavailable:
                break
            }
        }
    }
}

private struct AgentSidebarSectionMenu: Equatable {
    var sectionIDs: [AgentSidebarSectionID] = []
    var hasManualOrder = false
}

private struct AgentSidebarSectionMenuKey: PreferenceKey {
    static let defaultValue = AgentSidebarSectionMenu()

    static func reduce(value: inout AgentSidebarSectionMenu, nextValue: () -> AgentSidebarSectionMenu) {
        value = nextValue()
    }
}

@MainActor
private struct AgentSidebarSortHeaderButton: View {
    let agentModeVM: AgentModeViewModel
    let sidebarUI: AgentSessionSidebarUIStore
    let promptManager: PromptViewModel
    let activeWorkspaceID: UUID?
    let sectionMenu: AgentSidebarSectionMenu
    let metrics: AgentSidebarMetrics

    var body: some View {
        let snapshot = sidebarUI.snapshot
        let isSearching = !snapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let sectionIDs = sectionMenu.sectionIDs
        let allCollapsed = !sectionIDs.isEmpty && sectionIDs.allSatisfy { snapshot.collapsedSections.contains($0) }

        AgentSidebarSortMenuButton(
            sortConfig: snapshot.sortConfig,
            hasManualOrder: sectionMenu.hasManualOrder,
            hasCollapsibleSections: !sectionIDs.isEmpty,
            allSectionsCollapsed: allCollapsed,
            isSearching: isSearching,
            metrics: metrics,
            onSelectMode: { mode in
                agentModeVM.ui.sessionSidebar.setSortMode(mode)
            },
            onSelectReversed: { reversed in
                agentModeVM.ui.sessionSidebar.setSortReversed(reversed)
            },
            onToggleAllSections: {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if allCollapsed {
                        agentModeVM.expandSidebarSections(sectionIDs)
                    } else {
                        agentModeVM.collapseSidebarSections(sectionIDs)
                    }
                }
            },
            onResetCustomOrder: {
                guard let workspaceID = activeWorkspaceID else { return }
                AgentSidebarTabOrganizationService.resetCustomOrder(
                    workspaceID: workspaceID,
                    agentModeVM: agentModeVM,
                    promptManager: promptManager
                )
            }
        )
    }
}

// MARK: - Sessions List

private struct AgentSidebarSelectionRenderIdentity: Equatable {
    let workspaceID: UUID?
    let renderedOrder: [AgentSidebarSelectionIdentity]
}

/// Compact, evenly-sized pill used for the sidebar bulk-action row. Renders an
/// SF Symbol plus the affected-chat count and matches the app's plain,
/// `fontPreset`-scaled chip language rather than bordered system buttons.
private struct BulkActionChipLabel: View {
    let systemImage: String
    let count: Int
    var isDestructive = false
    var isHovered = false

    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    private var cornerRadius: CGFloat {
        fontPreset.scaledClamped(8, max: 11)
    }

    private var horizontalPadding: CGFloat {
        fontPreset.scaledClamped(6, max: 9)
    }

    private var verticalPadding: CGFloat {
        fontPreset.scaledClamped(5, max: 7)
    }

    private var iconSize: CGFloat {
        fontPreset.scaledClamped(11, max: 14)
    }

    private var fillColor: Color {
        if isDestructive {
            return Color.red.opacity(isHovered ? 0.22 : 0.12)
        }
        return Color(NSColor.labelColor).opacity(isHovered ? 0.14 : 0.07)
    }

    private var foreground: Color {
        if isDestructive {
            return .red
        }
        return isHovered ? Color(NSColor.labelColor) : .secondary
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .semibold))
            Text("\(count)")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(fillColor)
        )
        .foregroundStyle(foreground)
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

private struct BulkActionChip: View {
    let systemImage: String
    let verb: String
    let count: Int
    var isDestructive = false
    var tooltip: String?
    let action: () -> Void

    @State private var isHovered = false

    private var accessibilityText: String {
        "\(verb) \(count) \(count == 1 ? "chat" : "chats")"
    }

    var body: some View {
        Button(action: action) {
            BulkActionChipLabel(
                systemImage: systemImage,
                count: count,
                isDestructive: isDestructive,
                isHovered: isHovered
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .hoverTooltip(tooltip ?? verb)
        .accessibilityLabel(accessibilityText)
    }
}

struct AgentModeSessionsListView: View, Equatable {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    let agentModeVM: AgentModeViewModel
    let sidebarUI: AgentSessionSidebarUIStore
    /// Not observed: this list reads only `sidebarWorkspaceSnapshot`, mirrored below. Observing the
    /// whole prompt view model re-rendered the list on every unrelated publish (prompt text, presets,
    /// switching flags, dirty state), several times per session switch (#1373).
    let promptManager: PromptViewModel
    let currentTabID: UUID?
    /// Read in `body`; carried as an input so a workspace switch invalidates the equatable list.
    let activeWorkspaceID: UUID?
    @State private var workspaceSnapshot: PromptViewModel.SidebarWorkspaceSnapshot?
    private var isSearchingSessions: Bool {
        !sidebarUI.snapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var archivedSessionsExpanded: Bool {
        isSearchingSessions || !sidebarUI.snapshot.collapsedSections.contains(.archived)
    }

    @State private var showingClearArchivedConfirmation = false
    @State private var showingBulkDeleteConfirmation = false
    @State private var sessionLinkProjectionRevision: UInt64 = 0
    @State private var rowActions = AgentSidebarActiveRowActions()
    @State private var dragCoordinator = AgentSidebarDragCoordinator()
    @State private var renamingGroupName: String?
    @State private var renameGroupText = ""
    /// Anchor for Today/Yesterday headers. The list is skipped by equality on quiet updates, so a
    /// wall-clock read in `body` would keep yesterday's headers across a quiet midnight; the
    /// calendar day-change notification refreshes this state and re-renders the headers.
    private var dateSectionNow: Date {
        sidebarUI.snapshot.calendarDay
    }

    init(
        agentModeVM: AgentModeViewModel,
        sidebarUI: AgentSessionSidebarUIStore,
        promptManager: PromptViewModel,
        currentTabID: UUID?,
        activeWorkspaceID: UUID?
    ) {
        self.agentModeVM = agentModeVM
        self.sidebarUI = sidebarUI
        self.promptManager = promptManager
        self.currentTabID = currentTabID
        self.activeWorkspaceID = activeWorkspaceID
        _workspaceSnapshot = State(initialValue: promptManager.sidebarWorkspaceSnapshot)
    }

    /// The parent sidebar re-renders on any prompt or workspace publish; the list depends only on
    /// these references and the selected tab, plus its own observed sidebar store.
    static func == (lhs: AgentModeSessionsListView, rhs: AgentModeSessionsListView) -> Bool {
        lhs.agentModeVM === rhs.agentModeVM
            && lhs.sidebarUI === rhs.sidebarUI
            && lhs.promptManager === rhs.promptManager
            && lhs.currentTabID == rhs.currentTabID
            && lhs.activeWorkspaceID == rhs.activeWorkspaceID
    }

    private func rowModel(
        for item: AgentSidebarRenderedActiveRow,
        projection: AgentModeViewModel.SidebarListProjection,
        sidebarSnapshot: AgentSessionSidebarSnapshot,
        selectionState: AgentSidebarSelectionState,
        oversight: AgentSidebarRowOversightFacts,
        rootTabIDsBySection: [AgentSidebarSectionID: [UUID]]
    ) -> AgentSidebarActiveRowModel {
        let session = item.session
        let identity = AgentSidebarSelectionIdentity.active(tabID: session.tabID)
        let hasAgentSession = session.sessionID != nil
        let showsPinIndicator = !item.suppressesInlinePinIndicator && sidebarSnapshot.sidebarTab != .pinned
        let section = item.containingSection
        let isReorderableSection = section == .pinned || section?.groupName != nil
        var canMoveUp = false
        var canMoveDown = false
        if session.depth == 0, isReorderableSection, let section,
           let orderedIDs = rootTabIDsBySection[section], orderedIDs.count > 1
        {
            canMoveUp = orderedIDs.first != session.tabID
            canMoveDown = orderedIDs.last != session.tabID
        }
        return AgentSidebarActiveRowModel(
            session: session,
            workspaceID: projection.workspaceID,
            isActive: session.tabID == currentTabID,
            runState: agentModeVM.sidebarRunState(for: session, in: projection),
            attentionRunState: hasAgentSession ? sidebarSnapshot.attentionRunStateByTabID[session.tabID] : nil,
            oversight: oversight,
            isSelected: selectionState.selectedIdentities.contains(identity),
            showsSelectionPresentation: selectionState.showsSelectionPresentation,
            isInteractionEnabled: !selectionState.isMutationInFlight,
            commandProgressKind: selectionState.commandRowProgressOperation(
                for: identity,
                workspaceID: projection.workspaceID
            )?.kind,
            showsPinIndicator: showsPinIndicator,
            containingSection: section,
            availableSidebarGroups: projection.availableGroupNames,
            canMoveUpInSection: canMoveUp,
            canMoveDownInSection: canMoveDown
        )
    }

    /// Session-link notifications are global; re-render only when a rendered row's facts changed.
    /// Expanded archived rows derive creator labels from the same projections and are not tracked
    /// as facts, so they keep the previous unconditional invalidation.
    private func reconcileSessionLinkProjection() {
        guard archivedSessionsExpanded || sidebarUI.snapshot.sidebarTab == .overseers
            || rowActions.renderedOversightFactsChanged()
        else { return }
        sessionLinkProjectionRevision &+= 1
    }

    static func uniqueVisibleSessions(_ rows: [AgentSidebarRenderedActiveRow]) -> [AgentModeViewModel.SidebarSession] {
        var seen = Set<UUID>()
        return rows.filter { !$0.hidesRow }.map(\.session).filter { seen.insert($0.tabID).inserted }
    }

    private func rootTabIDsBySection(
        in filteredSessions: [AgentModeViewModel.SidebarSession]
    ) -> [AgentSidebarSectionID: [UUID]] {
        var map: [AgentSidebarSectionID: [UUID]] = [:]
        for session in filteredSessions where session.depth == 0 {
            if let group = session.searchFieldSource.sidebarGroup {
                map[.group(group), default: []].append(session.tabID)
            } else if session.isPinned {
                map[.pinned, default: []].append(session.tabID)
            }
        }
        return map
    }

    private func sectionHeaderContextMenuItems(
        for sectionID: AgentSidebarSectionID,
        isCollapsed: Bool,
        projection: AgentModeViewModel.SidebarListProjection,
        sidebarSnapshot: AgentSessionSidebarSnapshot,
        allowsDirectMutations: Bool
    ) -> [StableMenuItem] {
        let isSearching = !sidebarSnapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var items: [StableMenuItem] = [
            .action(isCollapsed ? "Expand Section" : "Collapse Section", isEnabled: !isSearching) {
                withAnimation(.easeInOut(duration: 0.15)) {
                    agentModeVM.toggleSidebarSectionCollapsed(sectionID)
                }
            }
        ]
        if !projection.availableSectionIDs.isEmpty {
            let allCollapsed = projection.availableSectionIDs.allSatisfy {
                sidebarSnapshot.collapsedSections.contains($0)
            }
            items.append(.action(
                allCollapsed ? "Expand All Sections" : "Collapse All Sections",
                isEnabled: !isSearching
            ) {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if allCollapsed {
                        agentModeVM.expandSidebarSections(projection.availableSectionIDs)
                    } else {
                        agentModeVM.collapseSidebarSections(projection.availableSectionIDs)
                    }
                }
            })
        }

        if sectionID == .pinned {
            items.append(.separator)
            for mode in AgentSidebarSortMode.allCases {
                items.append(.action("Sort by " + mode.title, isSelected: sidebarSnapshot.sortConfig.mode == mode) {
                    agentModeVM.ui.sessionSidebar.setSortMode(mode)
                })
            }
            if projection.hasManualOrder, allowsDirectMutations, let workspaceID = projection.workspaceID {
                items.append(.separator)
                items.append(.action("Reset Custom Order", imageSystemName: "arrow.counterclockwise") {
                    AgentSidebarTabOrganizationService.resetCustomOrder(
                        workspaceID: workspaceID,
                        agentModeVM: agentModeVM,
                        promptManager: promptManager
                    )
                })
            }
        } else if case let .group(groupName) = sectionID, allowsDirectMutations, let workspaceID = projection.workspaceID {
            let groups = projection.availableSectionIDs.compactMap(\.groupName)
            let groupIndex = groups.firstIndex(of: groupName)
            items.append(.separator)
            items.append(.action("Rename Group\u{2026}", imageSystemName: "pencil") {
                renameGroupText = groupName
                renamingGroupName = groupName
            })
            if let groupIndex, groups.count > 1 {
                items.append(.action("Move Group Up", isEnabled: groupIndex > 0, imageSystemName: "arrow.up") {
                    var reordered = groups
                    let moved = reordered.remove(at: groupIndex)
                    reordered.insert(moved, at: max(0, groupIndex - 1))
                    AgentSidebarTabOrganizationService.reorderGroups(
                        reordered,
                        workspaceID: workspaceID,
                        agentModeVM: agentModeVM,
                        promptManager: promptManager
                    )
                })
                items.append(.action("Move Group Down", isEnabled: groupIndex + 1 < groups.count, imageSystemName: "arrow.down") {
                    var reordered = groups
                    let moved = reordered.remove(at: groupIndex)
                    reordered.insert(moved, at: min(reordered.count, groupIndex + 1))
                    AgentSidebarTabOrganizationService.reorderGroups(
                        reordered,
                        workspaceID: workspaceID,
                        agentModeVM: agentModeVM,
                        promptManager: promptManager
                    )
                })
            }
            items.append(.separator)
            items.append(.action("Ungroup All Sessions", imageSystemName: "folder.badge.minus") {
                AgentSidebarTabOrganizationService.ungroupGroup(
                    groupName,
                    workspaceID: workspaceID,
                    agentModeVM: agentModeVM,
                    promptManager: promptManager
                )
            })
        }

        return items
    }

    private func unifiedSectionHeader(
        _ item: AgentSidebarRenderedActiveRow,
        projection: AgentModeViewModel.SidebarListProjection,
        sidebarSnapshot: AgentSessionSidebarSnapshot,
        allowsDirectMutations: Bool,
        rootTabIDsBySection: [AgentSidebarSectionID: [UUID]]
    ) -> AnyView? {
        guard item.showsHeader, let sectionID = item.sectionID else { return nil }
        let isSearching = !sidebarSnapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let dropEdge = dragCoordinator.dropEdge(for: .sectionHeader(sectionID))
        let subtitleBadge: String? = if sectionID == .pinned, sidebarSnapshot.sortConfig.mode == .custom {
            "Custom"
        } else {
            nil
        }

        let header = AgentSidebarSectionHeader(
            title: item.headerTitle,
            rowCount: item.sectionRowCount,
            isCollapsed: item.isSectionCollapsed,
            isFirst: item.isFirstHeader,
            containsActive: item.sectionContainsActive,
            attentionCount: item.sectionAttentionCount,
            subtitleBadge: subtitleBadge,
            isDropTargeted: dropEdge == .onto,
            isToggleDisabled: isSearching,
            contextMenuItems: {
                sectionHeaderContextMenuItems(
                    for: sectionID,
                    isCollapsed: item.isSectionCollapsed,
                    projection: projection,
                    sidebarSnapshot: sidebarSnapshot,
                    allowsDirectMutations: allowsDirectMutations
                )
            },
            onToggle: {
                withAnimation(.easeInOut(duration: 0.15)) {
                    agentModeVM.toggleSidebarSectionCollapsed(sectionID)
                }
            }
        )
        .overlay(alignment: .top) {
            if dropEdge == .before {
                AgentSidebarInsertionIndicator()
            }
        }
        .overlay(alignment: .bottom) {
            if dropEdge == .after {
                AgentSidebarInsertionIndicator()
            }
        }

        let canDragGroup = allowsDirectMutations && !isSearching && sidebarSnapshot.sidebarTab != .overseers
        if case let .group(groupName) = sectionID, canDragGroup {
            return AnyView(
                header
                    .onDrag {
                        dragCoordinator.beginGroupDrag(name: groupName, workspaceID: projection.workspaceID)
                    }
                    .onDrop(
                        of: [AgentSidebarDragCoordinator.dragType],
                        delegate: makeSectionHeaderDropDelegate(
                            targetSection: sectionID,
                            projection: projection,
                            rootTabIDsBySection: rootTabIDsBySection
                        )
                    )
            )
        }
        if allowsDirectMutations, !isSearching, sidebarSnapshot.sidebarTab != .overseers {
            return AnyView(
                header
                    .onDrop(
                        of: [AgentSidebarDragCoordinator.dragType],
                        delegate: makeSectionHeaderDropDelegate(
                            targetSection: sectionID,
                            projection: projection,
                            rootTabIDsBySection: rootTabIDsBySection
                        )
                    )
            )
        }
        return AnyView(header)
    }

    private func makeSectionHeaderDropDelegate(
        targetSection: AgentSidebarSectionID,
        projection: AgentModeViewModel.SidebarListProjection,
        rootTabIDsBySection: [AgentSidebarSectionID: [UUID]]
    ) -> AgentSidebarSectionHeaderDropDelegate {
        AgentSidebarSectionHeaderDropDelegate(
            targetSection: targetSection,
            coordinator: dragCoordinator,
            headerMidY: fontPreset.scaledClamped(14, max: 18),
            onPerformSessionDrop: { draggedTabID, source, destination in
                guard let workspaceID = projection.workspaceID, dragCoordinator.workspaceID == workspaceID,
                      agentModeVM.canPerformDirectSidebarCommand(
                          workspaceID: workspaceID, tabID: draggedTabID, expectedSessionID: dragCoordinator.sessionID,
                          prompt: promptManager, sourceSection: source
                      ) else { return false }
                switch destination {
                case .pinned:
                    var ordered = (rootTabIDsBySection[.pinned] ?? []).filter { $0 != draggedTabID }
                    ordered.insert(draggedTabID, at: 0)
                    return AgentSidebarTabOrganizationService.reorderPinnedSession(
                        tabID: draggedTabID,
                        orderedPinnedTabIDs: ordered,
                        workspaceID: workspaceID,
                        agentModeVM: agentModeVM,
                        promptManager: promptManager
                    )
                case let .group(groupName):
                    let existing = rootTabIDsBySection[.group(groupName)] ?? []
                    return AgentSidebarTabOrganizationService.moveSessionToGroup(
                        tabID: draggedTabID,
                        groupName: groupName,
                        insertIndex: 0,
                        orderedGroupTabIDs: existing,
                        unpinIfUngrouped: false,
                        workspaceID: workspaceID,
                        agentModeVM: agentModeVM,
                        promptManager: promptManager
                    )
                case .dateBucket, .allSessions:
                    return AgentSidebarTabOrganizationService.moveSessionToGroup(
                        tabID: draggedTabID,
                        groupName: nil,
                        insertIndex: nil,
                        orderedGroupTabIDs: nil,
                        unpinIfUngrouped: true,
                        workspaceID: workspaceID,
                        agentModeVM: agentModeVM,
                        promptManager: promptManager
                    )
                case .overseers, .overseenElsewhere, .archived:
                    return false
                }
            },
            onPerformGroupDrop: { draggedGroup, targetGroup, edge in
                let groups = projection.availableSectionIDs.compactMap(\.groupName)
                guard let workspaceID = projection.workspaceID, dragCoordinator.workspaceID == workspaceID,
                      groups.contains(draggedGroup) else { return false }
                var ordered = groups.filter { $0 != draggedGroup }
                guard let targetIndex = ordered.firstIndex(of: targetGroup) else { return false }
                let insertIndex = edge == .after ? targetIndex + 1 : targetIndex
                ordered.insert(draggedGroup, at: max(0, min(insertIndex, ordered.count)))
                return AgentSidebarTabOrganizationService.reorderGroups(
                    ordered,
                    workspaceID: workspaceID,
                    agentModeVM: agentModeVM,
                    promptManager: promptManager
                )
            }
        )
    }

    private func makeRowDropDelegate(
        targetTabID: UUID,
        targetSessionID: UUID?,
        targetSection: AgentSidebarSectionID,
        projection: AgentModeViewModel.SidebarListProjection,
        rootTabIDsBySection: [AgentSidebarSectionID: [UUID]]
    ) -> AgentSidebarRowDropDelegate {
        AgentSidebarRowDropDelegate(
            targetTabID: targetTabID,
            targetSection: targetSection,
            coordinator: dragCoordinator,
            rowMidY: fontPreset.scaledClamped(16, max: 20),
            onPerformSessionDrop: { draggedTabID, source, dropTargetTabID, destination, edge in
                guard let workspaceID = projection.workspaceID, dragCoordinator.workspaceID == workspaceID,
                      agentModeVM.canPerformDirectSidebarCommand(
                          workspaceID: workspaceID, tabID: draggedTabID, expectedSessionID: dragCoordinator.sessionID,
                          prompt: promptManager, sourceSection: source
                      ),
                      agentModeVM.canPerformDirectSidebarCommand(
                          workspaceID: workspaceID, tabID: dropTargetTabID, expectedSessionID: targetSessionID,
                          prompt: promptManager, sourceSection: destination
                      ) else { return false }
                switch destination {
                case .pinned:
                    var ordered = (rootTabIDsBySection[.pinned] ?? []).filter { $0 != draggedTabID }
                    guard let targetIndex = ordered.firstIndex(of: dropTargetTabID) else { return false }
                    let insertIndex = edge == .after ? min(ordered.count, targetIndex + 1) : targetIndex
                    ordered.insert(draggedTabID, at: max(0, min(insertIndex, ordered.count)))
                    return AgentSidebarTabOrganizationService.reorderPinnedSession(
                        tabID: draggedTabID,
                        orderedPinnedTabIDs: ordered,
                        workspaceID: workspaceID,
                        agentModeVM: agentModeVM,
                        promptManager: promptManager
                    )
                case let .group(groupName):
                    let existing = (rootTabIDsBySection[.group(groupName)] ?? []).filter { $0 != draggedTabID }
                    guard let targetIndex = existing.firstIndex(of: dropTargetTabID) else { return false }
                    let insertIndex = edge == .after ? min(existing.count, targetIndex + 1) : targetIndex
                    return AgentSidebarTabOrganizationService.moveSessionToGroup(
                        tabID: draggedTabID,
                        groupName: groupName,
                        insertIndex: insertIndex,
                        orderedGroupTabIDs: existing,
                        unpinIfUngrouped: false,
                        workspaceID: workspaceID,
                        agentModeVM: agentModeVM,
                        promptManager: promptManager
                    )
                case .dateBucket, .allSessions:
                    return AgentSidebarTabOrganizationService.moveSessionToGroup(
                        tabID: draggedTabID,
                        groupName: nil,
                        insertIndex: nil,
                        orderedGroupTabIDs: nil,
                        unpinIfUngrouped: true,
                        workspaceID: workspaceID,
                        agentModeVM: agentModeVM,
                        promptManager: promptManager
                    )
                case .overseers, .overseenElsewhere, .archived:
                    return false
                }
            }
        )
    }

    @AppStorage(SettingKeys.agentModeShowComposeTabsWithoutAgentSessions)
    private var showComposeTabsWithoutAgentSessions = false
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    private var listRowSpacing: CGFloat {
        fontPreset.scaledClamped(2, max: 3)
    }

    /// The shared gutter: row backgrounds line up with the tab track and search field.
    private var listHorizontalPadding: CGFloat {
        AgentSidebarMetrics(preset: fontPreset).gutter
    }

    private var listMessageTextInset: CGFloat {
        AgentSidebarMetrics(preset: fontPreset).rowTextInset
    }

    private var listMessageTrailingPadding: CGFloat {
        AgentSidebarMetrics(preset: fontPreset).rowHorizontalPadding
    }

    private var showMoreHorizontalPadding: CGFloat {
        fontPreset.scaledClamped(10, max: 14)
    }

    private var showMoreVerticalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 12)
    }

    private var dividerVerticalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 12)
    }

    private var bulkBarRowSpacing: CGFloat {
        fontPreset.scaledClamped(8, max: 10)
    }

    private var bulkChipSpacing: CGFloat {
        fontPreset.scaledClamped(6, max: 8)
    }

    private var bulkBarInnerHorizontalPadding: CGFloat {
        fontPreset.scaledClamped(10, max: 14)
    }

    private var bulkBarInnerVerticalPadding: CGFloat {
        fontPreset.scaledClamped(8, max: 11)
    }

    private var bulkBarCornerRadius: CGFloat {
        fontPreset.scaledClamped(12, max: 16)
    }

    var body: some View {
        #if DEBUG
            let _ = recordBodyMetric()
        #endif
        // The sidebar projection intentionally does not cache exact oversight facts. This revision is
        // bumped only when a session-link notification changed a rendered row's facts; equatable rows
        // then re-render just those rows without rebuilding row identity or row-local state.
        let _ = sessionLinkProjectionRevision
        let sidebarSnapshot = sidebarUI.snapshot
        let activeWorkspaceSnapshot = workspaceSnapshot.flatMap { snapshot in
            activeWorkspaceID == snapshot.workspaceID ? snapshot : nil
        }
        let snapshot = agentModeVM.sidebarListProjection(
            workspaceID: activeWorkspaceSnapshot?.workspaceID,
            composeTabs: activeWorkspaceSnapshot?.composeTabs ?? [],
            stashedTabs: activeWorkspaceSnapshot?.stashedTabs ?? [],
            currentTabID: currentTabID,
            sidebarSnapshot: sidebarSnapshot,
            archivedSessionsExpanded: archivedSessionsExpanded,
            showComposeTabsWithoutAgentSessions: showComposeTabsWithoutAgentSessions
        )
        let selectionRenderIdentity = AgentSidebarSelectionRenderIdentity(
            workspaceID: snapshot.workspaceID,
            renderedOrder: snapshot.renderedSelectionOrder
        )
        let defaultCollapseSeedKeys = snapshot.defaultCollapseSeedKeys
        // The Overseers tab arrives prebuilt (one-level groups, possibly repeating a session);
        // every other tab renders through the unified collapsible section pipeline.
        let renderedActiveRows = snapshot.overseerRenderedRows
            ?? AgentSidebarDateSectionBuilder.renderedActiveRowsWithSections(
                for: snapshot.pagedSessions,
                sortConfig: sidebarSnapshot.sortConfig,
                collapsedSections: sidebarSnapshot.collapsedSections,
                sectionSummaries: snapshot.sectionSummaries,
                searchText: sidebarSnapshot.searchText,
                currentTabID: currentTabID,
                attentionTabIDs: Set(sidebarSnapshot.attentionRunStateByTabID.keys),
                isRestoringBaseline: snapshot.isRestoringBaseline,
                now: dateSectionNow,
                perfRecorder: perfRecorder
            )
        #if DEBUG
            let _ = AgentSidebarRowRenderProbe.onActiveRowsRendered?(renderedActiveRows)
        #endif
        let selectionState = sidebarUI.selectionState
        let showsSelectionPresentation = selectionState.showsSelectionPresentation
        let isInteractionEnabled = !selectionState.isMutationInFlight
        let allowsDirectMutations = !showsSelectionPresentation && isInteractionEnabled
        let archivedHeaderProgressOperation = selectionState.archivedHeaderCommandProgressOperation.flatMap {
            $0.workspaceID == snapshot.workspaceID ? $0 : nil
        }
        let renderedProgressRowIdentities = snapshot.pagedSessions.map {
            AgentSidebarSelectionIdentity.active(tabID: $0.tabID)
        } + (archivedSessionsExpanded ? snapshot.pagedArchivedSessionTabsForRows.map {
            AgentSidebarSelectionIdentity.archived(stashedTabID: $0.id, tabID: $0.tab.id)
        } : [])
        let fallbackProgressOperation = selectionState.commandFallbackProgressOperation(
            existingIdentities: snapshot.existingSelectionIdentities,
            renderedIdentities: Set(renderedProgressRowIdentities),
            workspaceID: snapshot.workspaceID
        )
        // Bind before resolving any facts: an unbound owner resolves `.none`, and a first render
        // recorded with `.none` facts would stay stale behind row equality and the notification filter.
        let _ = rowActions.bind(agentModeVM: agentModeVM, promptManager: promptManager)
        // One entry per session: an occurrence repeated under several overseers shares its facts.
        let renderedRowSessions = Self.uniqueVisibleSessions(renderedActiveRows)
        let sectionRootTabIDs = rootTabIDsBySection(in: snapshot.filteredSessions)
        let oversightFactsByTabID = Dictionary(
            renderedRowSessions.map { ($0.tabID, rowActions.oversightFacts(for: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
        // Non-observed bookkeeping: rows skipped by equality read the current order from here.
        let _ = rowActions.recordRender(
            sessions: renderedRowSessions,
            renderedSelectionOrder: snapshot.renderedSelectionOrder,
            oversightFacts: oversightFactsByTabID,
            rootTabIDsBySection: sectionRootTabIDs
        )
        VStack(spacing: 4) {
            if showsSelectionPresentation {
                if let operation = selectionState.inFlightAction {
                    inFlightBulkActionBar(selectionState: selectionState, operation: operation)
                } else if let bulkTargets = agentModeVM.sidebarBulkMutationTargets(
                    selection: selectionState.selectedIdentities,
                    selectionWorkspaceID: selectionState.workspaceID,
                    projection: snapshot,
                    composeTabs: activeWorkspaceSnapshot?.composeTabs ?? [],
                    stashedTabs: activeWorkspaceSnapshot?.stashedTabs ?? []
                ) {
                    bulkActionBar(
                        selectionState: selectionState,
                        targets: bulkTargets,
                        renderedOrder: snapshot.renderedSelectionOrder
                    )
                }
            } else if let notice = selectionState.notice {
                bulkNotice(notice)
                    .padding(.horizontal, listHorizontalPadding)
                    .padding(.top, 4)
            }
            ScrollView {
                VStack(spacing: listRowSpacing) {
                    if snapshot.isOwnerPending {
                        // Owner adoption unresolved: no outgoing rows or target headings (§5.3).
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Restoring conversations\u{2026}")
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, listMessageTextInset)
                        .padding(.trailing, listMessageTrailingPadding)
                        .padding(.vertical, 6)
                        .accessibilityElement(children: .combine)
                    }
                    let isSearching = !sidebarSnapshot.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if !snapshot.isOwnerPending, renderedActiveRows.isEmpty, sidebarSnapshot.sidebarTab != .all {
                        Text(isSearching ? "No matching sessions" : sidebarSnapshot.sidebarTab.emptyTitle)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, listMessageTextInset)
                            .padding(.trailing, listMessageTrailingPadding)
                            .padding(.vertical, 8)
                    }
                    let allowsDragReorder = allowsDirectMutations && !isSearching && sidebarSnapshot.sidebarTab != .overseers
                    AgentSidebarKeyedRowList(
                        items: renderedActiveRows,
                        showsHeader: \.showsHeader,
                        headerTitle: \.headerTitle,
                        isFirstHeader: \.isFirstHeader,
                        customHeader: { item in
                            unifiedSectionHeader(
                                item,
                                projection: snapshot,
                                sidebarSnapshot: sidebarSnapshot,
                                allowsDirectMutations: allowsDirectMutations,
                                rootTabIDsBySection: sectionRootTabIDs
                            )
                        },
                        showsRow: { !$0.hidesRow }
                    ) { item in
                        activeRowView(
                            item: item,
                            projection: snapshot,
                            sidebarSnapshot: sidebarSnapshot,
                            selectionState: selectionState,
                            oversight: oversightFactsByTabID[item.session.tabID] ?? .none,
                            rootTabIDsBySection: sectionRootTabIDs,
                            allowsDragReorder: allowsDragReorder
                        )
                    }

                    if snapshot.hasMoreSessions {
                        Button {
                            agentModeVM.showMoreSidebarSessions(after: snapshot.pagedSessions, exemptRowIDs: snapshot.collapsedHeaderRowIDs)
                        } label: {
                            Text("Show more (\(snapshot.remainingSessionCount))")
                                .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, showMoreHorizontalPadding)
                        .padding(.vertical, showMoreVerticalPadding)
                        .foregroundColor(.accentColor)
                    }

                    if !snapshot.archivedSessionTabsForHeader.isEmpty || archivedHeaderProgressOperation != nil {
                        archivedSessionsSectionView(
                            projection: snapshot,
                            sidebarSnapshot: sidebarSnapshot,
                            selectionState: selectionState,
                            allowsDirectMutations: allowsDirectMutations,
                            archivedHeaderProgressOperation: archivedHeaderProgressOperation
                        )
                    }
                }
                .padding(.horizontal, listHorizontalPadding)
            }
            .overlay(alignment: .topTrailing) {
                if let fallbackProgressOperation {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                        .padding(6)
                        .background(.regularMaterial, in: Circle())
                        .padding(.top, 4)
                        .padding(.trailing, listHorizontalPadding)
                        .allowsHitTesting(false)
                        .accessibilityLabel(fallbackProgressOperation.kind.rowProgressAccessibilityLabel)
                }
            }
        }
        .id(snapshot.workspaceID)
        .preference(key: AgentSidebarSectionMenuKey.self, value: AgentSidebarSectionMenu(
            sectionIDs: snapshot.availableSectionIDs, hasManualOrder: snapshot.hasManualOrder
        ))
        .onAppear { sidebarUI.updateCalendarDay(AgentSidebarDayClock.now()) }
        .onReceive(
            NotificationCenter.default.publisher(
                for: .agentSessionLinkOverseerProjectionDidChange,
                object: agentModeVM
            )
            .receive(on: DispatchQueue.main)
        ) { _ in
            reconcileSessionLinkProjection()
        }
        .onReceive(NotificationCenter.default.publisher(for: .agentSessionLinkCandidatesDidChange).receive(on: DispatchQueue.main)) { _ in
            reconcileSessionLinkProjection()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
            sidebarUI.updateCalendarDay(AgentSidebarDayClock.now())
        }
        .onChange(of: promptManager.sidebarWorkspaceSnapshot, initial: true) { _, next in
            guard next != workspaceSnapshot else { return }
            workspaceSnapshot = next
        }
        .onDisappear { dragCoordinator.clear() }
        .task(id: activeWorkspaceID) {
            showingClearArchivedConfirmation = false
            showingBulkDeleteConfirmation = false
            renamingGroupName = nil
            dragCoordinator.clear()
        }
        .sheet(isPresented: Binding(
            get: { renamingGroupName != nil },
            set: { if !$0 { renamingGroupName = nil } }
        )) {
            if let oldName = renamingGroupName {
                AgentSidebarGroupNameSheet(
                    title: "Rename Sidebar Group",
                    confirmLabel: "Rename",
                    groupNameText: $renameGroupText,
                    onConfirm: { newName in
                        renamingGroupName = nil
                        guard let workspaceID = activeWorkspaceID else { return }
                        AgentSidebarTabOrganizationService.renameGroup(
                            from: oldName,
                            to: newName,
                            workspaceID: workspaceID,
                            agentModeVM: agentModeVM,
                            promptManager: promptManager
                        )
                    },
                    onCancel: {
                        renamingGroupName = nil
                    }
                )
            }
        }
        .task(id: selectionState.inFlightAction?.token) {
            guard selectionState.inFlightAction != nil else { return }
            showingClearArchivedConfirmation = false
            showingBulkDeleteConfirmation = false
        }
        .task(id: defaultCollapseSeedKeys) {
            agentModeVM.ui.sessionSidebar.seedDefaultCollapsedThreads(eligibleKeys: defaultCollapseSeedKeys)
        }
        .task(id: selectionRenderIdentity) {
            sidebarUI.reconcileSelection(
                renderedOrder: selectionRenderIdentity.renderedOrder,
                workspaceID: selectionRenderIdentity.workspaceID
            )
            if snapshot.renderedSelectionOrder.isEmpty {
                showingBulkDeleteConfirmation = false
            }
        }
    }

    @ViewBuilder
    private func activeRowView(
        item: AgentSidebarRenderedActiveRow,
        projection: AgentModeViewModel.SidebarListProjection,
        sidebarSnapshot: AgentSessionSidebarSnapshot,
        selectionState: AgentSidebarSelectionState,
        oversight: AgentSidebarRowOversightFacts,
        rootTabIDsBySection: [AgentSidebarSectionID: [UUID]],
        allowsDragReorder: Bool
    ) -> some View {
        let model = rowModel(
            for: item,
            projection: projection,
            sidebarSnapshot: sidebarSnapshot,
            selectionState: selectionState,
            oversight: oversight,
            rootTabIDsBySection: rootTabIDsBySection
        )
        let rowView = AgentSidebarActiveRow(model: model, actions: rowActions).equatable()
        if allowsDragReorder, item.session.depth == 0, let section = item.containingSection {
            let dropEdge = dragCoordinator.dropEdge(for: .row(item.session.tabID))
            rowView
                .overlay(alignment: .top) {
                    if dropEdge == .before {
                        AgentSidebarInsertionIndicator()
                    }
                }
                .overlay(alignment: .bottom) {
                    if dropEdge == .after {
                        AgentSidebarInsertionIndicator()
                    }
                }
                .overlay {
                    if dropEdge == .onto {
                        RoundedRectangle(cornerRadius: fontPreset.scaledClamped(14, max: 18), style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1.5)
                            .allowsHitTesting(false)
                    }
                }
                .onDrag {
                    dragCoordinator.beginSessionDrag(
                        tabID: item.session.tabID, sessionID: item.session.sessionID,
                        workspaceID: projection.workspaceID, sourceSection: section
                    )
                }
                .onDrop(
                    of: [AgentSidebarDragCoordinator.dragType],
                    delegate: makeRowDropDelegate(
                        targetTabID: item.session.tabID,
                        targetSessionID: item.session.sessionID,
                        targetSection: section,
                        projection: projection,
                        rootTabIDsBySection: rootTabIDsBySection
                    )
                )
        } else {
            rowView
        }
    }

    @ViewBuilder
    private func archivedSessionsSectionView(
        projection: AgentModeViewModel.SidebarListProjection,
        sidebarSnapshot: AgentSessionSidebarSnapshot,
        selectionState: AgentSidebarSelectionState,
        allowsDirectMutations: Bool,
        archivedHeaderProgressOperation: AgentSidebarBulkActionOperation?
    ) -> some View {
        Divider()
            .padding(.vertical, dividerVerticalPadding)

        VStack(spacing: listRowSpacing) {
            let archivedCount = archivedHeaderProgressOperation?.targetCount
                ?? projection.archivedSessionTabsForHeader.count
            AgentSidebarSectionHeader(
                title: "Archived Sessions",
                rowCount: archivedCount,
                isCollapsed: !archivedSessionsExpanded,
                isFirst: true,
                isToggleDisabled: isSearchingSessions,
                onToggle: {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        agentModeVM.toggleSidebarSectionCollapsed(.archived)
                    }
                }
            ) {
                archivedSectionTrailingControls(
                    projection: projection,
                    allowsDirectMutations: allowsDirectMutations,
                    archivedHeaderProgressOperation: archivedHeaderProgressOperation
                )
            }

            if archivedSessionsExpanded {
                ArchivedSessionsList(
                    tabs: projection.pagedArchivedSessionTabsForRows,
                    hasMore: projection.hasMoreArchivedSessions,
                    remainingCount: projection.remainingArchivedSessionCount,
                    dateInfoByStashedTabID: projection.archivedDateInfoByStashedTabID,
                    sessionIDByStashedTabID: projection.archivedSessionIDByStashedTabID,
                    workspaceID: projection.workspaceID,
                    selectionState: selectionState,
                    renderedOrder: projection.renderedSelectionOrder,
                    agentModeVM: agentModeVM,
                    creatorDisplayNames: agentModeVM.sidebarCreatorDisplayNames,
                    dateSectionNow: dateSectionNow,
                    usesDateBuckets: sidebarSnapshot.sortConfig.mode.usesDateBuckets,
                    promptManager: promptManager
                )
            }
        }
    }

    @ViewBuilder
    private func archivedSectionTrailingControls(
        projection: AgentModeViewModel.SidebarListProjection,
        allowsDirectMutations: Bool,
        archivedHeaderProgressOperation: AgentSidebarBulkActionOperation?
    ) -> some View {
        if archivedHeaderProgressOperation != nil {
            HStack(spacing: 5) {
                ProgressView().controlSize(.small)
                Text("Clearing…")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
            }
            .foregroundStyle(.tertiary)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Clearing archived sessions")
        } else {
            Button("Clear…") {
                showingClearArchivedConfirmation = true
            }
            .buttonStyle(.plain)
            .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
            .foregroundStyle(.tertiary)
            .disabled(!allowsDirectMutations)
            .popover(isPresented: $showingClearArchivedConfirmation, arrowEdge: .bottom) {
                clearArchivedConfirmationPopover(
                    projection: projection,
                    allowsDirectMutations: allowsDirectMutations
                )
            }
        }
    }

    private func clearArchivedConfirmationPopover(
        projection: AgentModeViewModel.SidebarListProjection,
        allowsDirectMutations: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Clear archived sessions?")
                .font(.headline)
            Text("This permanently deletes \(projection.archivedSessionTabsForHeader.count) archived sessions. Related active and archived sub-agent chats may also be deleted.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") {
                    showingClearArchivedConfirmation = false
                }
                Button("Clear") {
                    showingClearArchivedConfirmation = false
                    guard let workspaceID = projection.workspaceID,
                          agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
                    else { return }
                    let archivedTargets = Set(projection.archivedSessionTabsForHeader.map {
                        PromptViewModel.ArchivedTabMutationTarget(
                            stashedTabID: $0.id,
                            tabID: $0.tab.id
                        )
                    })
                    guard !archivedTargets.isEmpty else { return }
                    performBulkAction(
                        .delete,
                        origin: .command,
                        commandProgressPlacement: .archivedHeader,
                        targets: .init(
                            workspaceID: workspaceID,
                            activeDeleteTabIDs: [],
                            archivedDeleteTargets: archivedTargets,
                            stashTabIDs: [],
                            pinTabIDs: [],
                            unpinTabIDs: []
                        )
                    )
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!allowsDirectMutations)
            }
        }
        .padding()
        .frame(width: 300)
    }

    private func inFlightBulkActionBar(
        selectionState: AgentSidebarSelectionState,
        operation: AgentSidebarBulkActionOperation
    ) -> some View {
        let selectedCount = selectionState.selectedIdentities.count
        return bulkBarSurface {
            VStack(alignment: .leading, spacing: bulkBarRowSpacing) {
                HStack(spacing: 8) {
                    Text("1 selected")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                    Spacer(minLength: 8)
                    Text("Select All")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                    Text("Cancel")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                }
                HStack(spacing: bulkChipSpacing) {
                    BulkActionChipLabel(systemImage: "trash", count: operation.targetCount)
                }
            }
            .hidden()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: bulkBarRowSpacing) {
                    if selectedCount > 0 {
                        Text("\(selectedCount) selected")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                    } else {
                        Text("1 selected")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                            .hidden()
                            .accessibilityHidden(true)
                    }

                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("\(operation.kind.rawValue.capitalized) \(operation.targetCount) \(operation.targetCount == 1 ? "chat" : "chats")…")
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func bulkActionBar(
        selectionState: AgentSidebarSelectionState,
        targets: AgentModeViewModel.SidebarBulkMutationTargets,
        renderedOrder: [AgentSidebarSelectionIdentity]
    ) -> some View {
        let selectedCount = selectionState.selectedIdentities.count
        let deleteCount = targets.activeDeleteTabIDs.count + targets.archivedDeleteTargets.count
        let canSelectAll = selectedCount != renderedOrder.count
        return bulkBarSurface {
            VStack(alignment: .leading, spacing: bulkBarRowSpacing) {
                HStack(spacing: 8) {
                    Text("\(selectedCount) selected")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    Button("Select All") {
                        sidebarUI.selectAll(renderedOrder: renderedOrder, workspaceID: targets.workspaceID)
                    }
                    .buttonStyle(.plain)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                    .foregroundStyle(canSelectAll ? Color.accentColor : Color.secondary.opacity(0.5))
                    .disabled(!canSelectAll)
                    Button("Cancel") { sidebarUI.clearSelection() }
                        .buttonStyle(.plain)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .keyboardShortcut(.cancelAction)
                }

                HStack(spacing: bulkChipSpacing) {
                    if !targets.pinTabIDs.isEmpty {
                        BulkActionChip(systemImage: "pin", verb: "Pin", count: targets.pinTabIDs.count) {
                            performBulkAction(.pin, origin: .selection, commandProgressPlacement: nil, targets: targets)
                        }
                    }
                    if !targets.unpinTabIDs.isEmpty {
                        BulkActionChip(systemImage: "pin.slash", verb: "Unpin", count: targets.unpinTabIDs.count) {
                            performBulkAction(.unpin, origin: .selection, commandProgressPlacement: nil, targets: targets)
                        }
                    }
                    if !targets.stashTabIDs.isEmpty {
                        BulkActionChip(
                            systemImage: "tray.and.arrow.down",
                            verb: "Stash",
                            count: targets.stashTabIDs.count,
                            tooltip: "Stash — related sub-agent chats may also be stashed"
                        ) {
                            performBulkAction(.stash, origin: .selection, commandProgressPlacement: nil, targets: targets)
                        }
                    }
                    BulkActionChip(
                        systemImage: "trash",
                        verb: "Delete",
                        count: deleteCount,
                        isDestructive: true
                    ) {
                        showingBulkDeleteConfirmation = true
                    }
                    .popover(isPresented: $showingBulkDeleteConfirmation, arrowEdge: .bottom) {
                        bulkDeleteConfirmation(targets: targets)
                    }
                }

                if let notice = selectionState.notice {
                    bulkNotice(notice)
                }
            }
        }
    }

    private func bulkBarSurface(@ViewBuilder content: () -> some View) -> some View {
        content()
            .padding(.horizontal, bulkBarInnerHorizontalPadding)
            .padding(.vertical, bulkBarInnerVerticalPadding)
            .background(
                RoundedRectangle(cornerRadius: bulkBarCornerRadius, style: .continuous)
                    .fill(Color(NSColor.systemGray).opacity(0.12))
                    .overlay(
                        RoundedRectangle(cornerRadius: bulkBarCornerRadius, style: .continuous)
                            .stroke(Color(NSColor.systemGray).opacity(0.3), lineWidth: 0.5)
                    )
            )
            .padding(.horizontal, listHorizontalPadding)
            .padding(.top, 4)
    }

    @ViewBuilder
    private func bulkDeleteConfirmation(targets: AgentModeViewModel.SidebarBulkMutationTargets) -> some View {
        let count = targets.activeDeleteTabIDs.count + targets.archivedDeleteTargets.count
        VStack(alignment: .leading, spacing: 12) {
            Text("Delete \(count) chats?").font(.headline)
            Text("This permanently deletes \(targets.activeDeleteTabIDs.count) active chats and \(targets.archivedDeleteTargets.count) archived chats. Related sub-agent chats may also be removed. This cannot be undone.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { showingBulkDeleteConfirmation = false }
                    .keyboardShortcut(.cancelAction)
                Button("Delete", role: .destructive) {
                    showingBulkDeleteConfirmation = false
                    performBulkAction(.delete, origin: .selection, commandProgressPlacement: nil, targets: targets)
                }
            }
        }
        .padding()
        .frame(width: 340)
    }

    private func bulkNotice(_ notice: AgentSidebarBulkActionNotice) -> some View {
        let presentation: (icon: String, color: Color, accessibilityPrefix: String) = switch notice.severity {
        case .error:
            ("exclamationmark.triangle.fill", .red, "Error")
        case .warning:
            ("exclamationmark.triangle", .orange, "Warning")
        case .information:
            ("info.circle", .secondary, "Information")
        }
        return HStack(alignment: .top, spacing: 6) {
            Image(systemName: presentation.icon)
                .font(.system(size: fontPreset.scaledClamped(11, max: 14)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title).font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                Text(notice.message).font(fontPreset.swiftUIFont(sizeAtNormal: 10))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(presentation.accessibilityPrefix): \(notice.title). \(notice.message)")
            Spacer(minLength: 0)
            Button { sidebarUI.dismissBulkActionNotice() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .font(.system(size: fontPreset.scaledClamped(10, max: 13)))
                .accessibilityLabel("Dismiss action notice")
        }
        .foregroundStyle(presentation.color)
    }

    private func performBulkAction(
        _ action: AgentSidebarBulkActionKind,
        origin: AgentSidebarBulkActionOrigin,
        commandProgressPlacement: AgentSidebarCommandProgressPlacement?,
        targets: AgentModeViewModel.SidebarBulkMutationTargets
    ) {
        rowActions.performBulkAction(
            action,
            origin: origin,
            commandProgressPlacement: commandProgressPlacement,
            targets: targets
        )
    }

    #if DEBUG
        private func recordBodyMetric() {
            perfRecorder.increment("ui.body.agentSessionsList")
        }
    #endif
}

/// Date-bucket section header used by the Agent Mode sidebar (`Today` /
/// `Yesterday` / `Previous`).
///
/// Visual language:
/// - Title-case label at 11pt `.medium` / `.secondary` so the separator reads
///   as structural navigation rather than a bold heading — it stays
///   subordinate to the top-level "Archived Sessions" label (12pt semibold)
///   and to active row titles (13pt regular/semibold).
/// - No hairline divider: groups are broken by whitespace alone to stay out
///   of the way of the rounded pill row backgrounds that dominate the list.
/// - `isFirst` collapses the top padding on the leading header so the search
///   box / "Archived Sessions" affordance above doesn't produce a double gap,
///   while subsequent headers get a deliberate breathing-room break.
private struct AgentSidebarDateSectionHeader: View {
    let title: String
    var isFirst: Bool = false
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    private var metrics: AgentSidebarMetrics {
        AgentSidebarMetrics(preset: fontPreset)
    }

    private var topPadding: CGFloat {
        isFirst ? metrics.firstSectionHeaderTopPadding : fontPreset.scaledClamped(14, max: 20)
    }

    private var bottomPadding: CGFloat {
        fontPreset.scaledClamped(4, max: 6)
    }

    var body: some View {
        HStack(spacing: 0) {
            Text(title)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .textCase(nil)
            Spacer(minLength: 0)
        }
        .padding(.leading, metrics.rowTextInset)
        .padding(.trailing, metrics.rowHorizontalPadding)
        .padding(.top, topPadding)
        .padding(.bottom, bottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Clock for sidebar date headers. Tests substitute it to cross midnight deterministically.
@MainActor
enum AgentSidebarDayClock {
    static var now: () -> Date = { Date() }
}

/// One `ForEach`, keyed by each row's own id. The active list, the archived
/// list, and the click tests all use this view. A date-section or thread-group
/// `ForEach` around these rows changes identity during a press and cancels the tap.
struct AgentSidebarKeyedRowList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    let showsHeader: (Item) -> Bool
    let headerTitle: (Item) -> String
    let isFirstHeader: (Item) -> Bool
    /// Replaces the date header for an item (sidebar group sections).
    var customHeader: ((Item) -> AnyView?)?
    var showsRow: (Item) -> Bool = { _ in true }
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        ForEach(items) { item in
            if let header = customHeader?(item) {
                header
            } else if showsHeader(item) {
                AgentSidebarDateSectionHeader(
                    title: headerTitle(item),
                    isFirst: isFirstHeader(item)
                )
            }
            if showsRow(item) {
                row(item)
            }
        }
    }
}

// MARK: - Archived Sessions List

struct ArchivedSessionsList: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    let tabs: [StashedTab]
    let hasMore: Bool
    let remainingCount: Int
    let dateInfoByStashedTabID: [UUID: AgentModeViewModel.SidebarSessionDateInfo]
    let sessionIDByStashedTabID: [UUID: UUID]
    let workspaceID: UUID?
    let selectionState: AgentSidebarSelectionState
    let renderedOrder: [AgentSidebarSelectionIdentity]
    let agentModeVM: AgentModeViewModel
    let creatorDisplayNames: [UUID: String]
    /// Day anchor for Today/Yesterday buckets; owned by the list and refreshed at midnight.
    let dateSectionNow: Date
    var usesDateBuckets: Bool = true
    let promptManager: PromptViewModel
    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    private func deleteArchived(_ stashed: StashedTab) {
        guard let workspaceID,
              agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
        else { return }
        let target = PromptViewModel.ArchivedTabMutationTarget(
            stashedTabID: stashed.id,
            tabID: stashed.tab.id
        )
        let targets = AgentModeViewModel.SidebarBulkMutationTargets(
            workspaceID: workspaceID,
            activeDeleteTabIDs: [],
            archivedDeleteTargets: [target],
            stashTabIDs: [],
            pinTabIDs: [],
            unpinTabIDs: []
        )
        Task {
            await agentModeVM.performSidebarBulkAction(
                .delete,
                origin: .command,
                commandProgressPlacement: .row,
                targets: targets,
                promptManager: promptManager
            )
        }
    }

    var body: some View {
        let renderedItems: [AgentSidebarRenderedArchivedRow] = if usesDateBuckets {
            AgentSidebarDateSectionBuilder.renderedArchivedRows(
                for: AgentSidebarDateSectionBuilder.archivedSections(
                    for: tabs,
                    now: dateSectionNow,
                    dateInfo: { dateInfoByStashedTabID[$0.id] ?? agentModeVM.archivedSessionDateInfo(for: $0) },
                    perfRecorder: perfRecorder
                )
            )
        } else {
            tabs.map { stashed in
                let info = dateInfoByStashedTabID[stashed.id] ?? agentModeVM.archivedSessionDateInfo(for: stashed)
                return AgentSidebarRenderedArchivedRow(
                    row: AgentSidebarArchivedDateRow(stashed: stashed, dateInfo: info),
                    showsHeader: false,
                    isFirstHeader: false,
                    headerTitle: ""
                )
            }
        }
        VStack(spacing: fontPreset.scaledClamped(2, max: 3)) {
            AgentSidebarKeyedRowList(
                items: renderedItems,
                showsHeader: \.showsHeader,
                headerTitle: \.headerTitle,
                isFirstHeader: \.isFirstHeader
            ) { item in
                let stashed = item.row.stashed
                let identity = AgentSidebarSelectionIdentity.archived(
                    stashedTabID: stashed.id,
                    tabID: stashed.tab.id
                )
                let stashedSessionID = sessionIDByStashedTabID[stashed.id]
                let creator = stashedSessionID.flatMap {
                    agentModeVM.agentSidebarLaneCreator(
                        tabID: stashed.tab.id,
                        expectedSessionID: $0,
                        names: creatorDisplayNames,
                        archived: true
                    )
                }
                AgentStashedSessionRow(
                    stashed: stashed,
                    createdByLabel: creator?.label,
                    onOpenCreator: {
                        guard let stashedSessionID,
                              let creatorSessionID = creator?.sessionID,
                              agentModeVM.agentSessionLinkLaneCreatorSessionID(tabID: stashed.tab.id, expectedSessionID: stashedSessionID) == creatorSessionID
                        else { return }
                        Task { await AgentSidebarCreatorNavigation.openIfAvailable(creatorSessionID) }
                    },
                    isSelected: selectionState.selectedIdentities.contains(identity),
                    showsSelectionPresentation: selectionState.showsSelectionPresentation,
                    isInteractionEnabled: !selectionState.isMutationInFlight,
                    commandProgressKind: selectionState.commandRowProgressOperation(
                        for: identity,
                        workspaceID: workspaceID
                    )?.kind,
                    onSelectionGesture: { gesture in
                        agentModeVM.handleSidebarSelectionGesture(
                            gesture,
                            identity: identity,
                            renderedOrder: renderedOrder,
                            workspaceID: workspaceID
                        )
                    },
                    onRestore: {
                        Task {
                            guard let workspaceID,
                                  agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
                            else { return }
                            if let workspace = agentModeVM.workspaceManager?.activeWorkspace, workspace.id == workspaceID,
                               agentModeVM.presentRunningSessionTranscript(
                                   tabID: stashed.tab.id, expectedSessionID: stashedSessionID, in: workspace
                               )
                            { return }
                            await promptManager.unstashTab(stashed.id)
                        }
                    },
                    onDelete: { deleteArchived(stashed) },
                    sessionIDCopyAction: .systemClipboard(
                        sessionID: sessionIDByStashedTabID[stashed.id]
                    ),
                    metrics: AgentStashedSessionRowMetrics(fontPreset: fontPreset)
                )
            }
            if hasMore {
                Button {
                    agentModeVM.showMoreArchivedSidebarSessions()
                } label: {
                    Text("Show more (\(remainingCount))")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 12, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, fontPreset.scaledClamped(10, max: 14))
                .padding(.vertical, fontPreset.scaledClamped(8, max: 12))
                .foregroundColor(.accentColor)
            }
        }
        .padding(.top, fontPreset.scaledClamped(4, max: 6))
    }
}

// MARK: - Stashed Row Metrics

extension AgentSidebarMetrics {
    /// The sidebar owns the App-layer font managers; the header controls file stays free of them.
    init(preset: FontScalePreset) {
        gutter = preset.scaledClamped(10, max: 14)
        rowHorizontalPadding = preset.scaledClamped(10, max: 14)
        rowSpacing = preset.scaledClamped(8, max: 11)
        firstSectionHeaderTopPadding = preset.scaledClamped(2, max: 3)
        searchHeight = preset.scaledClamped(28, min: 28, max: 38)
        trackHeight = preset.scaledClamped(26, min: 26, max: 34)
        trackInset = preset.scaledClamped(2, min: 2, max: 3)
        controlSpacing = preset.scaledClamped(8, max: 11)
        topInset = preset.scaledClamped(8, max: 11)
        searchToFirstHeaderGap = preset.scaledClamped(16, max: 22)
        searchIconSize = preset.scaledClamped(12, max: 16)
        searchFont = preset.swiftUIFont(sizeAtNormal: 13)
        tabFont = preset.swiftUIFont(sizeAtNormal: 12, weight: .medium)
    }
}

extension AgentStashedSessionRowMetrics {
    /// The sidebar owns the App-layer font managers; the row file itself stays free of them.
    init(fontPreset: FontScalePreset) {
        rowMinHeight = fontPreset.scaledClamped(30, min: 30, max: 40)
        rowHorizontalPadding = fontPreset.scaledClamped(10, max: 14)
        rowVerticalPadding = fontPreset.scaledClamped(6, max: 8)
        rowCornerRadius = fontPreset.scaledClamped(16, max: 20)
        rowSpacing = fontPreset.scaledClamped(8, max: 11)
        titlePinSpacing = fontPreset.scaledClamped(6, max: 8)
        titleVStackSpacing = fontPreset.scaledClamped(2, max: 3)
        leadingIconSize = fontPreset.scaledClamped(12, max: 15)
        leadingIconSlotWidth = AgentSidebarMetrics.statusPlateSize
        pinIconSize = fontPreset.scaledClamped(10, max: 13)
        titleFont = fontPreset.swiftUIFont(sizeAtNormal: 13)
    }
}
