import RepoPromptDesignSystem
import RepoPromptInstrumentation
import RepoPromptWorkspaceContext
import SwiftUI

struct AgentModeDetailWithSidebarView: View {
    @Environment(\.agentModePerfRecorder) private var perfRecorder
    let agentModeVM: AgentModeViewModel
    let runtimeVM: AgentRuntimeSidebarViewModel
    let statusPillsUI: AgentStatusPillsUIStore
    let contextBuilderAgentVM: ContextBuilderAgentViewModel
    let oracleViewModel: OracleViewModel
    let promptManager: PromptViewModel
    let workspaceSearchService: WorkspaceSearchService
    let selectionCoordinator: WorkspaceSelectionCoordinator
    #if DEBUG
        let stressHarness: AgentChatStressHarness?
    #endif
    let windowID: Int
    let currentTabID: UUID?
    let codexManagedLoginAction: CodexManagedLoginAction

    @State private var isContextBuilderQuestionPresented = false

    var body: some View {
        #if DEBUG
            let _ = perfRecorder.increment("ui.body.agentModeDetailWithSidebar")
        #endif
        AgentContextInspectorPresenter(
            drawerStore: agentModeVM.ui.contextDrawer,
            statusPillsUI: statusPillsUI,
            promptManager: promptManager,
            runtimeVM: runtimeVM,
            contextBuilderAgentVM: contextBuilderAgentVM,
            oracleViewModel: oracleViewModel,
            selectionCoordinator: selectionCoordinator,
            workspaceSearchService: workspaceSearchService,
            agentModeVM: agentModeVM,
            windowID: windowID,
            currentTabID: currentTabID
        ) {
            #if DEBUG
                AgentModeChatDetailView(
                    agentModeVM: agentModeVM,
                    transcriptUI: agentModeVM.ui.transcript,
                    runInteractionUI: agentModeVM.ui.runInteraction,
                    statusPillsUI: statusPillsUI,
                    openContextDrawerFiles: { agentModeVM.ui.contextDrawer.toggle(tab: .files) },
                    contextBuilderAgentVM: contextBuilderAgentVM,
                    isContextBuilderQuestionPresented: isContextBuilderQuestionPresented,
                    oracleViewModel: oracleViewModel,
                    promptManager: promptManager,
                    workspaceSearchService: workspaceSearchService,
                    selectionCoordinator: selectionCoordinator,
                    stressHarness: stressHarness,
                    runtimeVM: runtimeVM,
                    windowID: windowID,
                    currentTabID: currentTabID,
                    codexManagedLoginAction: codexManagedLoginAction
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topTrailing) {
                    if let stressHarness, stressHarness.configuration.showOverlay {
                        AgentChatStressHarnessPanel(harness: stressHarness, currentTabID: currentTabID)
                            .padding(.top, 14)
                            .padding(.trailing, 14)
                    }
                }
            #else
                AgentModeChatDetailView(
                    agentModeVM: agentModeVM,
                    transcriptUI: agentModeVM.ui.transcript,
                    runInteractionUI: agentModeVM.ui.runInteraction,
                    statusPillsUI: statusPillsUI,
                    openContextDrawerFiles: { agentModeVM.ui.contextDrawer.toggle(tab: .files) },
                    contextBuilderAgentVM: contextBuilderAgentVM,
                    isContextBuilderQuestionPresented: isContextBuilderQuestionPresented,
                    oracleViewModel: oracleViewModel,
                    promptManager: promptManager,
                    workspaceSearchService: workspaceSearchService,
                    selectionCoordinator: selectionCoordinator,
                    runtimeVM: runtimeVM,
                    windowID: windowID,
                    currentTabID: currentTabID,
                    codexManagedLoginAction: codexManagedLoginAction
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
        .onAppear { synchronizePresentedTab(currentTabID) }
        .onReceive(contextBuilderAgentVM.$pendingAskUser) { _ in
            syncContextBuilderQuestionPresentation()
        }
        .onReceive(promptManager.fileManager.$selectionStateRevision.removeDuplicates()) { _ in
            syncRuntimeMetricsSelectionCountFromActiveUIIfCurrent()
        }
        .onReceive(selectionCoordinator.changes) { change in
            syncRuntimeMetricsSelectionCount(from: change)
        }
        .onChange(of: currentTabID) { _, tabID in
            synchronizePresentedTab(tabID)
        }
        #if DEBUG
        .onDisappear { stressHarness?.pause() }
        #endif
    }

    private func synchronizePresentedTab(_ tabID: UUID?) {
        syncContextBuilderQuestionPresentation()
        agentModeVM.syncComposerUIState(tabID: tabID)
        agentModeVM.syncTranscriptUIState()
        agentModeVM.syncRunInteractionUIState()
        agentModeVM.ui.statusPills.update(agentModeVM.makeStatusPillsSnapshot())
        syncRuntimeMetricsSelectionCount()
        #if DEBUG
            stressHarness?.bootstrapIfNeeded(currentTabID: tabID)
        #endif
    }

    private func syncContextBuilderQuestionPresentation() {
        isContextBuilderQuestionPresented = contextBuilderAgentVM.pendingAskUser(for: currentTabID) != nil
    }

    private var runtimeMetricsTargetTabID: UUID? {
        currentTabID ?? promptManager.activeComposeTabID
    }

    private func syncRuntimeMetricsSelectionCount() {
        guard let targetTabID = runtimeMetricsTargetTabID,
              let snapshot = selectionCoordinator.selectionSnapshot(for: targetTabID, flushPendingUIIfActive: true)
        else {
            agentModeVM.syncRuntimeMetricsUIState(liveSelectedFileCount: nil, liveSelectionSummary: nil)
            return
        }
        syncRuntimeMetricsSelectionCount(selection: snapshot.selection)
    }

    private func syncRuntimeMetricsSelectionCountFromActiveUIIfCurrent() {
        guard runtimeMetricsTargetTabID == selectionCoordinator.activeTabID() else { return }
        syncRuntimeMetricsSelectionCount()
    }

    private func syncRuntimeMetricsSelectionCount(from change: WorkspaceSelectionCoordinator.Change) {
        guard change.tabID == runtimeMetricsTargetTabID else { return }
        syncRuntimeMetricsSelectionCount(selection: change.selection)
    }

    private func syncRuntimeMetricsSelectionCount(selection: StoredSelection) {
        let summary = AgentContextExportResolver.selectionSummary(for: selection)
        agentModeVM.syncRuntimeMetricsUIState(
            liveSelectedFileCount: summary.totalExplicitFileCount,
            liveSelectionSummary: summary
        )
    }
}

struct AgentContextInspectorColumnMetrics: Equatable {
    let minimumWidth: CGFloat
    let idealWidth: CGFloat
    let maximumWidth: CGFloat
}

enum AgentContextInspectorColumnSizing {
    private static let shellMinimumWidth: CGFloat = 320
    private static let preferredWidthRatio: CGFloat = 2.0 / 3.0
    private static let minimumChatColumnWidth: CGFloat = 360
    private static let absoluteMaximumWidth: CGFloat = 800

    static func metrics(forDetailWidth detailWidth: CGFloat) -> AgentContextInspectorColumnMetrics {
        guard detailWidth.isFinite, detailWidth > 0 else {
            return AgentContextInspectorColumnMetrics(
                minimumWidth: shellMinimumWidth,
                idealWidth: shellMinimumWidth,
                maximumWidth: shellMinimumWidth
            )
        }

        let availableWidth = detailWidth.rounded(.down)
        let maximumPreservingChat = availableWidth - minimumChatColumnWidth
        let maximumWidth = max(shellMinimumWidth, min(absoluteMaximumWidth, maximumPreservingChat))
        let preferredWidth = availableWidth * preferredWidthRatio
        let idealWidth = min(max(preferredWidth, shellMinimumWidth), maximumWidth)

        return AgentContextInspectorColumnMetrics(
            minimumWidth: shellMinimumWidth,
            idealWidth: idealWidth,
            maximumWidth: maximumWidth
        )
    }
}

private struct AgentContextInspectorPresenter<PrimaryContent: View>: View {
    let drawerStore: AgentContextDrawerUIStore
    let statusPillsUI: AgentStatusPillsUIStore
    @ObservedObject var presentationStore: AgentContextDrawerPresentationStore
    let promptManager: PromptViewModel
    let runtimeVM: AgentRuntimeSidebarViewModel
    let contextBuilderAgentVM: ContextBuilderAgentViewModel
    let oracleViewModel: OracleViewModel
    let selectionCoordinator: WorkspaceSelectionCoordinator
    let workspaceSearchService: WorkspaceSearchService
    @StateObject private var fileBrowseModel: AgentContextFileBrowseModel
    let agentModeVM: AgentModeViewModel
    let windowID: Int
    let currentTabID: UUID?
    let primaryContent: PrimaryContent
    @State private var detailWidthBucket: CGFloat = 960

    init(
        drawerStore: AgentContextDrawerUIStore,
        statusPillsUI: AgentStatusPillsUIStore,
        promptManager: PromptViewModel,
        runtimeVM: AgentRuntimeSidebarViewModel,
        contextBuilderAgentVM: ContextBuilderAgentViewModel,
        oracleViewModel: OracleViewModel,
        selectionCoordinator: WorkspaceSelectionCoordinator,
        workspaceSearchService: WorkspaceSearchService,
        agentModeVM: AgentModeViewModel,
        windowID: Int,
        currentTabID: UUID?,
        @ViewBuilder primaryContent: () -> PrimaryContent
    ) {
        self.drawerStore = drawerStore
        self.statusPillsUI = statusPillsUI
        _presentationStore = ObservedObject(wrappedValue: drawerStore.presentation)
        self.promptManager = promptManager
        self.runtimeVM = runtimeVM
        self.contextBuilderAgentVM = contextBuilderAgentVM
        self.oracleViewModel = oracleViewModel
        self.selectionCoordinator = selectionCoordinator
        self.workspaceSearchService = workspaceSearchService
        _fileBrowseModel = StateObject(wrappedValue: AgentContextFileBrowseModel(
            service: AgentContextFileBrowseService(
                store: promptManager.workspaceFileContextStore,
                searchService: workspaceSearchService
            ),
            estimator: AgentContextFileSizeEstimator()
        ) { paths, targetState, identity, lookupContext in
            await selectionCoordinator.setPreResolvedFilePathsInSelection(
                paths,
                targetState: targetState,
                for: identity,
                lookupContext: lookupContext
            )
        })
        self.agentModeVM = agentModeVM
        self.windowID = windowID
        self.currentTabID = currentTabID
        self.primaryContent = primaryContent()
    }

    private static func quantizedDetailWidth(_ width: CGFloat) -> CGFloat {
        guard width.isFinite, width > 0 else { return 960 }
        return max(320, (width / 16).rounded(.down) * 16)
    }

    var body: some View {
        let metrics = AgentContextInspectorColumnSizing.metrics(forDetailWidth: detailWidthBucket)

        primaryContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .inspector(isPresented: presentationBinding) {
                AgentContextDrawerActiveSessionBridge(
                    statusPillsUI: statusPillsUI,
                    currentTabID: currentTabID
                ) { sessionID in
                    AgentContextControlDrawerView(
                        drawerStore: drawerStore,
                        detailStore: drawerStore.detail,
                        isPresented: presentationStore.isPresented,
                        promptManager: promptManager,
                        runtimeVM: runtimeVM,
                        contextBuilderAgentVM: contextBuilderAgentVM,
                        oracleViewModel: oracleViewModel,
                        selectionCoordinator: selectionCoordinator,
                        fileBrowseModel: fileBrowseModel,
                        windowID: windowID,
                        currentTabID: currentTabID,
                        activeAgentSessionID: sessionID,
                        worktreeBindingsProvider: { sessionID, tabID in
                            agentModeVM.worktreeBindings(forAgentSessionID: sessionID, tabID: tabID)
                        }
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(NSColor.windowBackgroundColor))
                .clipped()
                .inspectorColumnWidth(
                    min: metrics.minimumWidth,
                    ideal: metrics.idealWidth,
                    max: metrics.maximumWidth
                )
            }
            // Size from the entire detail host. Measuring only the chat pane
            // would feed the inspector's own width back into its maximum.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGFloat.self) { proxy in
                Self.quantizedDetailWidth(proxy.size.width)
            } action: { bucket in
                detailWidthBucket = bucket
            }
    }

    private var presentationBinding: Binding<Bool> {
        Binding(
            get: { presentationStore.isPresented },
            set: { isPresented in
                if isPresented {
                    drawerStore.open()
                } else {
                    drawerStore.close()
                }
            }
        )
    }
}

/// Status pills can still describe the old tab while the new one is being presented.
struct AgentContextDrawerSession: Equatable {
    let tabID: UUID?
    let sessionID: UUID?

    func sessionID(for presentedTabID: UUID?) -> UUID? {
        guard let presentedTabID, tabID == presentedTabID else { return nil }
        return sessionID
    }
}

private extension AgentStatusPillsSnapshot {
    var drawerSession: AgentContextDrawerSession {
        AgentContextDrawerSession(tabID: currentTabID, sessionID: activeAgentSessionID)
    }
}

/// Only the presented inspector observes the tab and session pair.
private struct AgentContextDrawerActiveSessionBridge<Content: View>: View {
    let statusPillsUI: AgentStatusPillsUIStore
    let currentTabID: UUID?
    let content: (UUID?) -> Content
    @State private var selection: AgentContextDrawerSession

    init(
        statusPillsUI: AgentStatusPillsUIStore,
        currentTabID: UUID?,
        @ViewBuilder content: @escaping (UUID?) -> Content
    ) {
        self.statusPillsUI = statusPillsUI
        self.currentTabID = currentTabID
        self.content = content
        _selection = State(initialValue: statusPillsUI.snapshot.drawerSession)
    }

    var body: some View {
        content(selection.sessionID(for: currentTabID))
            .onReceive(statusPillsUI.$snapshot.map(\.drawerSession).removeDuplicates()) { next in
                if selection != next {
                    selection = next
                }
            }
    }
}
