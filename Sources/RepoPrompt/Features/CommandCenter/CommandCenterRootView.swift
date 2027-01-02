import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI

/// Non-publishing lifetime container so `CommandCenterRootView` owns its scene models without
/// subscribing the entire `NavigationSplitView` tree to sidebar, conversation, or composer ticks.
@MainActor
final class CommandCenterSceneModels: ObservableObject {
    let model: CommandCenterReadModel
    let conversation = CommandCenterConversationModel.appModel()
    let composer = CommandCenterComposerModel()

    init(model: CommandCenterReadModel) {
        self.model = model
    }

    func start(select: @escaping (CommandCenterSessionRow.ID) -> Void, cancelNavigation: @escaping () -> Void) {
        model.start { [weak self] active in
            guard let self else { return }
            if active {
                installCreationCallback(select: select)
                composer.start()
            } else {
                cancelNavigation()
                conversation.stop()
                composer.stop()
            }
        }
    }

    private func installCreationCallback(select: @escaping (CommandCenterSessionRow.ID) -> Void) {
        composer.openInWorkspace = { [weak composer, weak model] in
            guard let composer, let project = composer.projectID else { return }
            let row = model?.snapshot.sessions.first { .session($0.id) == composer.target }
            composer.openProject(workspaceID: project, row: row)
        }
        composer.onCreatedSession = { [weak conversation] id, source in
            select(id)
            conversation?.presentCreatedSession(id, source: source)
        }
    }
}

/// Additive scene: no regular workspace sidebar, selection, or bottom panels are mounted here.
struct CommandCenterRootView: View {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var sceneModels = CommandCenterSceneModels(model: .appModel())
    @SceneStorage("commandCenterSidebarTab") private var sidebarTab = AgentSidebarTab.all.rawValue
    @State private var search = ""
    @State private var selected: CommandCenterSessionRow.ID?
    @State private var navigationError: String?
    @State private var navigationTask: Task<Void, Never>?

    var body: some View {
        let isCommandCenterEnabled = GlobalSettingsStore.shared.experimentalCommandCenter()
        Group {
            if isCommandCenterEnabled {
                browser
            } else {
                ContentUnavailableView(
                    "Command Center is disabled",
                    systemImage: "rectangle.split.2x1",
                    description: Text("Enable Command Center in Settings → Experimental.")
                )
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .background(
            CommandCenterConversationLoadedBridge(
                conversation: sceneModels.conversation,
                composer: sceneModels.composer
            )
        )
        .onAppear {
            AppWindowOpener.shared.install { openWindow(id: "main", value: $0) }
            AppWindowOpener.shared.commandCenter.install { openWindow(id: "command-center") }
            let selection = $selected
            let navigation = $navigationTask
            sceneModels.start(select: { selection.wrappedValue = $0 }, cancelNavigation: {
                navigation.wrappedValue?.cancel()
                navigation.wrappedValue = nil
            })
        }
        .onDisappear {
            sceneModels.model.stop()
        }
    }

    private var browser: some View {
        NavigationSplitView {
            CommandCenterSidebarColumn(
                model: sceneModels.model,
                conversation: sceneModels.conversation,
                composer: sceneModels.composer,
                sidebarTab: $sidebarTab,
                search: $search,
                selected: $selected,
                onNavigate: { workspaceID, row in navigate(workspaceID, session: row) }
            )
            .navigationSplitViewColumnWidth(min: 260, ideal: 330, max: 440)
        } detail: {
            VStack(spacing: 0) {
                if let navigationError {
                    Text(navigationError).foregroundStyle(.red).padding(8)
                }
                CommandCenterDetailNoticesView(composer: sceneModels.composer)
                CommandCenterConversationPane(
                    conversation: sceneModels.conversation,
                    hasSelection: selected != nil,
                    onOpenInWorkspace: { workspaceID in
                        navigate(workspaceID, session: selectedRow())
                    }
                )
                CommandCenterComposerPane(
                    model: sceneModels.model,
                    composer: sceneModels.composer,
                    onOpenInWorkspace: { workspaceID in
                        navigate(workspaceID, session: selectedRow())
                    }
                )
            }
            .modifier(
                CommandCenterNavigationTitleModifier(
                    model: sceneModels.model,
                    conversation: sceneModels.conversation,
                    composer: sceneModels.composer,
                    selected: selected
                )
            )
        }
        .toolbar(removing: .sidebarToggle)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                CommandCenterNewSessionToolbarButton(composer: sceneModels.composer) {
                    selected = nil
                    sceneModels.conversation.newSession(projectID: sceneModels.composer.projectID)
                    sceneModels.composer.newDraft(projectID: sceneModels.composer.projectID)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                CommandCenterOpenInWorkspaceToolbarButton(
                    composer: sceneModels.composer,
                    isNavigating: navigationTask != nil,
                    onOpen: { projectID in
                        navigate(projectID, session: selectedRow())
                    }
                )
            }
        }
    }

    private func selectedRow() -> CommandCenterSessionRow? {
        sceneModels.model.snapshot.sessions.first { $0.id == selected }
    }

    private func navigate(_ workspaceID: UUID, session: CommandCenterSessionRow? = nil) {
        guard navigationTask == nil else { return }
        navigationTask = Task {
            let result = await CommandCenterNavigation.open(workspaceID: workspaceID, session: session)
            guard !Task.isCancelled else { return }
            navigationError = result
            navigationTask = nil
        }
    }
}

private struct CommandCenterConversationLoadedBridge: View {
    let conversation: CommandCenterConversationModel
    let composer: CommandCenterComposerModel

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: conversation.snapshot?.windowID) { _, windowID in
                if windowID != nil, let id = conversation.selectedID {
                    composer.selectedConversationLoaded(id)
                }
            }
            .onChange(of: conversation.snapshot?.tabID) { _, tabID in
                if tabID != nil, conversation.snapshot?.windowID != nil, let id = conversation.selectedID {
                    composer.selectedConversationLoaded(id)
                }
            }
    }
}

private struct CommandCenterSendingDisabledModifier: ViewModifier {
    let composer: CommandCenterComposerModel

    func body(content: Content) -> some View {
        content.disabled(composer.isSending)
    }
}

private struct CommandCenterNavigationTitleModifier: ViewModifier {
    let model: CommandCenterReadModel
    let conversation: CommandCenterConversationModel
    let composer: CommandCenterComposerModel
    let selected: CommandCenterSessionRow.ID?

    private var windowTitle: String {
        let selectedRow = model.snapshot.sessions.first { $0.id == selected }
        let title = conversation.snapshot?.title ?? selectedRow?.name ?? "New session"
        return composer.projectID.map { projectID in
            let workspaceName = model.snapshot.workspaces.first { $0.id == projectID }?.name ?? projectID.uuidString
            return "\(title) — \(workspaceName)"
        } ?? "Command Center"
    }

    func body(content: Content) -> some View {
        content.navigationTitle(windowTitle)
    }
}

private struct CommandCenterNewSessionToolbarButton: View {
    let composer: CommandCenterComposerModel
    let action: () -> Void

    var body: some View {
        Button("New session", systemImage: "square.and.pencil", action: action)
            .disabled(composer.isSending)
    }
}

private struct CommandCenterOpenInWorkspaceToolbarButton: View {
    let composer: CommandCenterComposerModel
    let isNavigating: Bool
    let onOpen: (UUID) -> Void

    var body: some View {
        if let projectID = composer.projectID {
            Button("Open in workspace", systemImage: "arrow.up.right.square") {
                onOpen(projectID)
            }
            .disabled(isNavigating)
        }
    }
}

private struct CommandCenterSidebarColumn: View {
    @Environment(\.repoPromptFontScalePreset) private var fontScalePreset
    let model: CommandCenterReadModel
    let conversation: CommandCenterConversationModel
    let composer: CommandCenterComposerModel
    @Binding var sidebarTab: String
    @Binding var search: String
    @Binding var selected: CommandCenterSessionRow.ID?
    let onNavigate: (UUID, CommandCenterSessionRow?) -> Void
    @State private var coveragePopover = false

    private var tab: AgentSidebarTab {
        AgentSidebarTab(rawValue: sidebarTab) ?? .all
    }

    private var metrics: AgentSidebarMetrics {
        .init(preset: fontScalePreset)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: metrics.controlSpacing) {
                AgentSidebarTabStrip(selection: tab, metrics: metrics) { sidebarTab = $0.rawValue }
                AgentSidebarSearchField(text: $search, placeholder: tab.searchPlaceholder, metrics: metrics)
            }
            .padding(.horizontal, metrics.gutter)
            .padding(.top, max(0, metrics.topInset))
            .padding(.bottom, metrics.bottomInset)

            List(selection: $selected) {
                let rows = CommandCenterSidebarProjection.rows(snapshot: model.snapshot, tab: tab, search: search)
                ForEach(rows) { item in
                    if item.showsHeader {
                        Text(item.bucket.title).font(.caption).foregroundStyle(.secondary)
                    }
                    sessionRow(item).tag(item.id)
                }
                if rows.isEmpty {
                    if model.snapshot.catalogCoverage?.contains("Loading") == true {
                        ProgressView("Loading sessions…")
                    } else {
                        Text(
                            tab == .active && !model.snapshot.coverage.isEmpty
                                ? "No matching live sessions witnessed; some owners or history are unavailable."
                                : tab.emptyTitle
                        )
                        .foregroundStyle(.secondary)
                    }
                }
                ForEach(model.snapshot.workspaces.filter { ($0.savedCount ?? 0) > $0.savedLimit && $0.savedLimit < 1000 }) { workspace in
                    Button("More from \(workspace.name)…") {
                        model.loadSaved(workspaceID: workspace.id, more: true)
                    }
                }
            }
            .listStyle(.sidebar)
            .modifier(CommandCenterSendingDisabledModifier(composer: composer))
            .onChange(of: selected) { _, id in
                guard let id, composer.target != .session(id), let row = model.snapshot.sessions.first(where: { $0.id == id }) else { return }
                conversation.select(row)
                composer.selectSession(row.id)
            }

            if !model.snapshot.coverage.isEmpty {
                Button("Some project history is unavailable", systemImage: "info.circle") { coveragePopover.toggle() }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                    .padding(10)
                    .popover(isPresented: $coveragePopover) {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(model.snapshot.coverage.enumerated()), id: \.offset) { _, text in
                                Text(text).font(.caption)
                            }
                            Button("Refresh saved inventory") {
                                Task { await model.refresh() }
                            }
                        }
                        .padding()
                        .frame(width: 340)
                    }
            }
        }
    }

    private func sessionRow(_ item: CommandCenterSidebarProjection.Item) -> some View {
        let row = item.row.session
        return CommandCenterRecentSessionRow(row: row, project: item.row.workspaceName)
            .contextMenu {
                Button("Open in workspace") { onNavigate(row.workspaceID, row) }
                Button("Reload conversation") {
                    selected = row.id
                    conversation.select(row)
                    composer.selectSession(row.id)
                }
                Button("Copy session ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.sessionID.uuidString, forType: .string)
                }
            }
    }
}

private struct CommandCenterDetailNoticesView: View {
    let composer: CommandCenterComposerModel

    var body: some View {
        Group {
            if let notice = composer.notice {
                Text(notice).font(.callout).foregroundStyle(.secondary).padding(8)
            }
            if composer.isSending {
                ProgressView("Preparing message…").controlSize(.small).padding(6)
            }
            if let recovery = composer.recoveredDraft {
                VStack(alignment: .leading) {
                    Text("Preserved draft (not automatically resent)").font(.caption)
                    Text(recovery.text).textSelection(.enabled).lineLimit(8)
                    ForEach(recovery.attachments) { attachment in
                        if case let .localFile(path) = attachment.source {
                            Text(path).font(.caption).textSelection(.enabled)
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private enum CommandCenterConversationRowID: Hashable {
    case showEarlier
    case message(UUID)
    case pendingInteraction
}

private enum CommandCenterConversationRowKey: Equatable {
    case showEarlier(isDisabled: Bool)
    case message(
        item: AgentChatItem,
        windowID: Int,
        currentWorkspaceID: UUID?,
        currentTabID: UUID?
    )
    case pendingInteraction(workspaceID: UUID)
}

private struct CommandCenterConversationPane: View {
    let conversation: CommandCenterConversationModel
    let hasSelection: Bool
    let onOpenInWorkspace: (UUID) -> Void

    @State private var scrollToBottomToken: UInt64 = 0
    @State private var lastTailKey: String?

    var body: some View {
        if conversation.isLoading {
            ProgressView("Loading selected conversation…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let snapshot = conversation.snapshot {
            let resetKey = "\(snapshot.workspaceID.uuidString):\(snapshot.tabID?.uuidString ?? "none")"
            let rows = buildConversationRows(snapshot: snapshot)

            AppKitVirtualizedListView(
                resetToken: resetKey,
                rows: rows,
                contentInsets: NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20),
                rowSpacing: 10,
                observesDynamicHeight: true,
                scrollToBottomToken: scrollToBottomToken
            ) { _, key in
                switch key {
                case let .showEarlier(isDisabled):
                    AnyView(
                        HStack {
                            Button("Show earlier messages") { conversation.showEarlier() }
                                .disabled(isDisabled)
                            Spacer(minLength: 0)
                        }
                    )
                case let .message(item, rowWindowID, rowWorkspaceID, rowTabID):
                    AnyView(
                        CommandCenterConversationBubbleRow(
                            item: item,
                            windowID: rowWindowID,
                            currentWorkspaceID: rowWorkspaceID,
                            currentTabID: rowTabID
                        )
                        .equatable()
                    )
                case let .pendingInteraction(workspaceID):
                    AnyView(
                        HStack {
                            Text("This session needs your response.")
                            Button("Open in workspace") { onOpenInWorkspace(workspaceID) }
                            Spacer(minLength: 0)
                        }
                        .font(.callout)
                        .padding(10)
                    )
                }
            }
            .onAppear {
                if lastTailKey != resetKey {
                    lastTailKey = resetKey
                    scrollToBottomToken &+= 1
                }
            }
            .onChange(of: resetKey) { _, nextKey in
                lastTailKey = nextKey
                scrollToBottomToken &+= 1
            }
        } else {
            ContentUnavailableView(
                hasSelection ? "Conversation not loaded" : "New session",
                systemImage: "bubble.left.and.bubble.right",
                description: Text(conversation.message ?? "Choose a project, or select a recent session.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func buildConversationRows(
        snapshot: CommandCenterConversationModel.Snapshot
    ) -> [AppKitVirtualizedListRow<CommandCenterConversationRowID, CommandCenterConversationRowKey>] {
        let visibleRows = snapshot.rows.filter { !MCPIntegrationHelper.isRepoPromptAskUserToolName($0.toolName) }
        let windowID = snapshot.windowID ?? 0
        let currentWorkspaceID = snapshot.windowID == nil ? nil : snapshot.workspaceID
        let currentTabID = snapshot.windowID == nil ? nil : snapshot.tabID

        var rows: [AppKitVirtualizedListRow<CommandCenterConversationRowID, CommandCenterConversationRowKey>] = []
        rows.reserveCapacity(visibleRows.count + 2)
        if snapshot.hasEarlierRows {
            rows.append(.init(
                id: .showEarlier,
                renderKey: .showEarlier(isDisabled: conversation.rowLimit >= 5000),
                estimatedHeight: 34
            ))
        }
        for item in visibleRows {
            rows.append(.init(
                id: .message(item.id),
                renderKey: .message(
                    item: item,
                    windowID: windowID,
                    currentWorkspaceID: currentWorkspaceID,
                    currentTabID: currentTabID
                ),
                estimatedHeight: item.kind == .user ? 72 : 120
            ))
        }
        if snapshot.hasPendingInteraction {
            rows.append(.init(
                id: .pendingInteraction,
                renderKey: .pendingInteraction(workspaceID: snapshot.workspaceID),
                estimatedHeight: 44
            ))
        }
        return rows
    }
}

private struct CommandCenterConversationBubbleRow: View, Equatable {
    let item: AgentChatItem
    let windowID: Int
    let currentWorkspaceID: UUID?
    let currentTabID: UUID?

    var body: some View {
        AgentMessageBubble(
            item: item,
            windowID: windowID,
            currentWorkspaceID: currentWorkspaceID,
            currentTabID: currentTabID,
            suppressAskUserTranscriptUI: true
        )
    }
}

private struct CommandCenterComposerPane: View {
    let model: CommandCenterReadModel
    let composer: CommandCenterComposerModel
    let onOpenInWorkspace: (UUID) -> Void
    @State private var editorReset = false
    @State private var composerInset: CGFloat = 0
    @State private var transcriptClearance: CGFloat = 0
    @FocusState private var editorFocused: Bool

    var body: some View {
        let resources = composer.catalogDonor
        AgentInputBar(
            agentModeVM: resources?.agentModeViewModel,
            composerUI: composer.composerUI,
            statusPillsUI: composer.statusPillsUI,
            openContextDrawerFiles: {
                if let id = composer.projectID {
                    onOpenInWorkspace(id)
                }
            },
            oracleViewModel: resources?.oracleViewModel,
            promptManager: composer.hasWorkspaceResources ? resources?.promptManager : nil,
            workspaceSearchService: composer.hasWorkspaceResources ? resources?.workspaceSearchService : nil,
            selectionCoordinator: composer.hasWorkspaceResources ? resources?.selectionCoordinator : nil,
            runtimeVM: resources?.agentModeViewModel.ui.runtimeMetrics.runtimeVM,
            windowID: resources?.windowID ?? 0,
            currentTabID: composer.presentationID,
            subject: composer.subject,
            actionsOverride: composer.actions(),
            ownerIsCurrent: { !composer.isConfiguring && GlobalSettingsStore.shared.experimentalCommandCenter() },
            projectChip: AnyView(
                CommandCenterProjectChipView(
                    model: model,
                    composer: composer,
                    onOpenInWorkspace: onOpenInWorkspace
                )
            ),
            selectWorkflowOverride: { composer.selectWorkflow($0) },
            resetTextFieldTrigger: $editorReset,
            composerBottomInset: $composerInset,
            transcriptBottomClearance: $transcriptClearance,
            isFocused: _editorFocused
        )
        .id(composer.presentationID)
        .disabled(composer.isConfiguring || composer.isUnavailableSession)
    }
}

private struct CommandCenterProjectChipView: View {
    @Environment(\.repoPromptFontScalePreset) private var fontScalePreset
    let model: CommandCenterReadModel
    let composer: CommandCenterComposerModel
    let onOpenInWorkspace: (UUID) -> Void

    var body: some View {
        if case .draft = composer.target {
            CommandCenterProjectPicker(
                projects: model.snapshot.projects,
                selectedID: composer.projectID,
                selectedName: composer.openedProject.flatMap { $0.id == composer.projectID ? $0.name : nil },
                recentID: composer.openedProject?.id,
                isDisabled: { id in model.snapshot.workspaces.first { $0.id == id }?.unavailable == true },
                choose: composer.chooseProject,
                openFolder: { composer.openFolder() }
            )
            .disabled(composer.isSending || composer.isOpeningFolder)
            if composer.destinations.count > 1 || composer.chosenWindowID != nil {
                Menu {
                    Button("Choose exact destination") { composer.chooseWindow(nil) }
                    ForEach(composer.destinations, id: \.self) { id in
                        Button("Window \(id)") { composer.chooseWindow(id) }
                    }
                } label: {
                    Label(composer.chosenWindowID.map { "Window \($0)" } ?? "Choose window", systemImage: "macwindow")
                }
            }
        } else if let project = composer.projectID {
            let workspaceName = model.snapshot.workspaces.first { $0.id == project }?.name ?? project.uuidString
            AgentWorkspaceContextPill(title: workspaceName, systemImage: "folder") {
                onOpenInWorkspace(project)
            }
            .lineLimit(1)
            .frame(maxWidth: fontScalePreset.scaledClamped(170, max: 220), alignment: .leading)
        }
    }
}
