import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import SwiftUI

/// Oversight and copy facts for one active sidebar row, resolved once per list render.
///
/// The row previously re-resolved these inside its own body through closures, which made every
/// row's inputs incomparable. Capturing them as values lets an unrelated link-candidate or
/// projection notification leave unchanged rows untouched (#1373).
struct AgentSidebarRowOversightFacts: Equatable {
    var role = AgentSessionOversightRole.none
    var summary: AgentSidebarOversightSummary?
    var targetEndpoint: DomainAgentSessionLinkEndpointIdentity?
    var creatorSessionID: UUID?
    var creatorDisplayName: String?
    var copySessionIDTarget: AgentSessionCopyIDTarget?
    /// Live preconditions of identity-only oversight preparation. Non-nil only while the row still
    /// lacks an exact endpoint; a change re-runs the preparation task once those settle.
    var preparationKey: AgentSidebarOversightPreparationKey?

    static let none = AgentSidebarRowOversightFacts()
}

/// Inputs `prepareSidebarOversightSession` gates on that a row would otherwise never observe.
struct AgentSidebarOversightPreparationKey: Hashable {
    let sessionID: UUID
    let hasLiveSession: Bool
    let hasLoadedPersistedState: Bool
    let isLoading: Bool
    let bindingTransitionInProgress: Bool
    let isDirty: Bool
}

/// Every value an active sidebar row renders. Equality is the row's whole render identity:
/// anything the row shows must be here, and nothing else may invalidate it.
struct AgentSidebarActiveRowModel: Equatable {
    let session: AgentModeViewModel.SidebarSession
    let workspaceID: UUID?
    let isActive: Bool
    let runState: AgentSessionRunState
    let attentionRunState: AgentSessionRunState?
    let oversight: AgentSidebarRowOversightFacts
    let isSelected: Bool
    let showsSelectionPresentation: Bool
    let isInteractionEnabled: Bool
    let commandProgressKind: AgentSidebarBulkActionKind?
    var showsPinIndicator: Bool = true
    var containingSection: AgentSidebarSectionID?
    var availableSidebarGroups: [String] = []
    var canMoveUpInSection: Bool = false
    var canMoveDownInSection: Bool = false

    var identity: AgentSidebarSelectionIdentity {
        .active(tabID: session.tabID)
    }
}

#if DEBUG
    /// Test probe for `AgentSessionRow` body evaluations, keyed by row title. Production never sets it.
    @MainActor
    enum AgentSidebarRowRenderProbe {
        static var onSessionRowBody: ((String) -> Void)?
        /// Reports the model each active row body renders.
        static var onActiveRowBody: ((AgentSidebarActiveRowModel) -> Void)?
        /// Includes model work performed before SwiftUI evaluates an equatable row's body.
        static var onOversightLookup: ((UUID) -> Void)?
        /// Reports the stashed tab ID each archived row body renders.
        static var onStashedRowBody: ((UUID) -> Void)?
        /// Reports the active rows (with their headers) each list body renders.
        static var onActiveRowsRendered: (([AgentSidebarRenderedActiveRow]) -> Void)?
        /// Reports unequal row models so tests can name the field that invalidated a row.
        static var onActiveRowModelChange: ((AgentSidebarActiveRowModel, AgentSidebarActiveRowModel) -> Void)?
    }
#endif

/// Shared, non-observed action owner for one sidebar list.
///
/// Rows skipped by equality keep the closures from their last render, so those closures must
/// never capture values that can change without changing the row model. Anything list-wide
/// (the rendered selection order, the bound view models) is read from here at call time.
///
/// Deliberately not observable: the owning list writes it from `body` (`bind`, `recordRender`).
/// Adding `@Published` state here would turn those writes into update-during-render cycles.
@MainActor
final class AgentSidebarActiveRowActions {
    private(set) weak var agentModeVM: AgentModeViewModel?
    private weak var promptManager: PromptViewModel?
    /// Latest rendered selection order; shift-range and Cmd-A read it at gesture time.
    private(set) var renderedSelectionOrder: [AgentSidebarSelectionIdentity] = []
    /// Latest root tab IDs grouped by section; context-menu & drag reorder read from here.
    private(set) var renderedRootTabIDsBySection: [AgentSidebarSectionID: [UUID]] = [:]
    private var trackedWorkspaceID: UUID?
    private var archivedTabsForHeader: [StashedTab] = []
    /// Tracks only rows currently mounted in the viewport so oversight-fact lookups and
    /// session-link notification filtering stay O(visible) instead of O(all sessions).
    private var trackedMaterializedRows: [
        AgentSidebarActiveOccurrenceID: (session: AgentModeViewModel.SidebarSession, facts: AgentSidebarRowOversightFacts)
    ] = [:]

    func bind(agentModeVM: AgentModeViewModel, promptManager: PromptViewModel) {
        self.agentModeVM = agentModeVM
        self.promptManager = promptManager
    }

    /// Records list-wide metadata for the current render. Drops tracked materialized rows on
    /// workspace change so notification filtering cannot hold onto stale workspaces.
    func recordRender(
        workspaceID: UUID?,
        renderedSelectionOrder: [AgentSidebarSelectionIdentity],
        rootTabIDsBySection: [AgentSidebarSectionID: [UUID]] = [:],
        archivedTabsForHeader: [StashedTab] = []
    ) {
        self.archivedTabsForHeader = archivedTabsForHeader
        self.renderedSelectionOrder = renderedSelectionOrder
        renderedRootTabIDsBySection = rootTabIDsBySection
        if trackedWorkspaceID != workspaceID {
            trackedWorkspaceID = workspaceID
            trackedMaterializedRows.removeAll(keepingCapacity: true)
        }
    }

    struct ArchiveClearRequest: Identifiable {
        let id = UUID()
        let workspaceID: UUID
        let targets: Set<PromptViewModel.ArchivedTabMutationTarget>
    }

    /// Only capture or validate the target set during confirmation. Archive membership
    /// can change without changing the count shown by a reused header.
    private var archivedTargets: Set<PromptViewModel.ArchivedTabMutationTarget> {
        Set(archivedTabsForHeader.map { .init(stashedTabID: $0.id, tabID: $0.tab.id) })
    }

    func archiveClearRequest() -> ArchiveClearRequest? {
        guard let workspaceID = trackedWorkspaceID, !archivedTabsForHeader.isEmpty else { return nil }
        return ArchiveClearRequest(workspaceID: workspaceID, targets: archivedTargets)
    }

    func isCurrent(_ request: ArchiveClearRequest) -> Bool {
        request.workspaceID == trackedWorkspaceID && request.targets == archivedTargets
    }

    /// Resolve the destination when the drop happens. A reused host can outlive
    /// multiple reorders without any change to the target row's render key.
    func dropPosition(
        in section: AgentSidebarSectionID,
        moving tabID: UUID,
        relativeTo target: UUID?,
        edge: AgentSidebarDropEdge
    ) -> (remaining: [UUID], index: Int)? {
        guard let roots = renderedRootTabIDsBySection[section] else { return nil }
        let remaining = roots.filter { $0 != tabID }
        guard let target else { return (remaining, 0) }
        guard let index = remaining.firstIndex(of: target) else { return nil }
        return (remaining, edge == .after ? index + 1 : index)
    }

    /// Resolves oversight facts for a materialized row and records them for notification filtering.
    func resolveAndRecordOversightFacts(
        for session: AgentModeViewModel.SidebarSession,
        occurrenceID: AgentSidebarActiveOccurrenceID
    ) -> AgentSidebarRowOversightFacts {
        let facts = oversightFacts(for: session)
        // Only appearance registers a new occurrence. Keep its facts current while mounted.
        if trackedMaterializedRows[occurrenceID] != nil {
            trackedMaterializedRows[occurrenceID] = (session: session, facts: facts)
        }
        return facts
    }

    /// Register mounted rows and report any drift between building a row and displaying it.
    func recordRowAppeared(
        occurrenceID: AgentSidebarActiveOccurrenceID,
        session: AgentModeViewModel.SidebarSession,
        renderedFacts: AgentSidebarRowOversightFacts
    ) -> Bool {
        let currentFacts = oversightFacts(for: session)
        trackedMaterializedRows[occurrenceID] = (session: session, facts: renderedFacts)
        return currentFacts != renderedFacts
    }

    func recordRowDisappeared(occurrenceID: AgentSidebarActiveOccurrenceID) {
        trackedMaterializedRows.removeValue(forKey: occurrenceID)
    }

    /// Bounded current oversight facts for one row. Reads only in-memory projections.
    func oversightFacts(for session: AgentModeViewModel.SidebarSession) -> AgentSidebarRowOversightFacts {
        #if DEBUG
            AgentSidebarRowRenderProbe.onOversightLookup?(session.tabID)
        #endif
        guard let agentModeVM, let sessionID = session.sessionID else { return .none }
        let creator = agentModeVM.agentSidebarLaneCreator(tabID: session.tabID, expectedSessionID: sessionID)
        let targetEndpoint = agentModeVM.agentSidebarOversightTargetEndpoint(
            tabID: session.tabID,
            expectedSessionID: sessionID
        )
        let role = targetEndpoint.map { agentModeVM.agentSidebarOversightRole(for: $0) } ?? .none
        return AgentSidebarRowOversightFacts(
            role: role,
            // The row renders the summary only inside its role mark. The summary also carries
            // window-wide counts (available observers) that change for every row whenever any one
            // session's eligibility changes, so unmarked rows must not depend on it.
            summary: role.hasMark
                ? targetEndpoint.flatMap {
                    Self.renderedSummary(agentModeVM.agentSidebarOversightSummary(for: $0))
                }
                : nil,
            targetEndpoint: targetEndpoint,
            creatorSessionID: creator?.sessionID,
            creatorDisplayName: creator?.label,
            copySessionIDTarget: agentModeVM.agentSessionCopyIDTarget(
                tabID: session.tabID,
                sessionID: sessionID,
                tabName: session.title
            ),
            preparationKey: Self.preparationKey(
                agentModeVM: agentModeVM,
                tabID: session.tabID,
                sessionID: sessionID,
                targetEndpoint: targetEndpoint
            )
        )
    }

    private static func preparationKey(
        agentModeVM: AgentModeViewModel,
        tabID: UUID,
        sessionID: UUID,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity?
    ) -> AgentSidebarOversightPreparationKey? {
        guard targetEndpoint == nil else { return nil }
        let live = agentModeVM.sessions[tabID]
        return AgentSidebarOversightPreparationKey(
            sessionID: sessionID,
            hasLiveSession: live != nil,
            hasLoadedPersistedState: live?.hasLoadedPersistedState ?? false,
            isLoading: live?.persistedLoadTask != nil,
            bindingTransitionInProgress: live?.bindingTransitionInProgress ?? false,
            isDirty: live?.isDirty ?? false
        )
    }

    /// Click-time check for the verbatim Copy Session ID fallback: the row's tab must still resolve
    /// to the captured session in the active workspace.
    func isCurrentRowSessionID(_ sessionID: UUID, tabID: UUID, workspaceID: UUID?) -> Bool {
        guard let agentModeVM, let promptManager, let workspaceID,
              agentModeVM.workspaceManager?.activeWorkspaceID == workspaceID,
              let snapshot = promptManager.sidebarWorkspaceSnapshot, snapshot.workspaceID == workspaceID
        else { return false }
        return agentModeVM.agentChatsSidebarSessions(for: snapshot.composeTabs)
            .first { $0.tabID == tabID }?.sessionID == sessionID
    }

    /// Recorded facts mirror what a closed row renders. `observerIneligibleReason` is overlaid from
    /// the process-wide persistence presentation, whose updates post no sidebar invalidation, and
    /// the row never renders it: menus re-resolve the reason when they open. Keeping it out stops
    /// recorded facts drifting from the live projection between notifications.
    nonisolated static func renderedSummary(_ summary: AgentSidebarOversightSummary?) -> AgentSidebarOversightSummary? {
        guard var summary else { return nil }
        summary.observerIneligibleReason = nil
        return summary
    }

    /// Whether a session-link notification changed anything a materialized row shows. Global
    /// candidate notifications fire for every window on any binding or eligibility change;
    /// only a real change to materialized rows may re-render the list.
    func renderedOversightFactsChanged() -> Bool {
        trackedMaterializedRows.values.contains { entry in
            oversightFacts(for: entry.session) != entry.facts
        }
    }

    func handleArchivedSelectionGesture(
        _ gesture: AgentSidebarSelectionGesture,
        model: AgentSidebarArchivedRowModel
    ) -> AgentSidebarSelectionGestureDisposition {
        guard let agentModeVM else { return .ignored }
        return agentModeVM.handleSidebarSelectionGesture(
            gesture,
            identity: model.identity,
            renderedOrder: renderedSelectionOrder,
            workspaceID: model.workspaceID
        )
    }

    func openArchivedCreator(_ model: AgentSidebarArchivedRowModel) {
        guard let agentModeVM,
              let stashedSessionID = model.sessionID,
              let creatorSessionID = model.creatorSessionID,
              agentModeVM.agentSessionLinkLaneCreatorSessionID(
                  tabID: model.tabID,
                  expectedSessionID: stashedSessionID
              ) == creatorSessionID
        else { return }
        Task { await AgentSidebarCreatorNavigation.openIfAvailable(creatorSessionID) }
    }

    func restoreArchived(_ model: AgentSidebarArchivedRowModel) {
        guard let agentModeVM, let promptManager else { return }
        Task {
            guard let workspaceID = model.workspaceID,
                  agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
            else { return }
            if let workspace = agentModeVM.workspaceManager?.activeWorkspace,
               workspace.id == workspaceID,
               agentModeVM.presentRunningSessionTranscript(
                   tabID: model.tabID,
                   expectedSessionID: model.sessionID,
                   in: workspace
               )
            { return }
            await promptManager.unstashTab(model.stashedID)
        }
    }

    func deleteArchived(_ model: AgentSidebarArchivedRowModel) {
        guard let agentModeVM,
              let workspaceID = model.workspaceID,
              agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
        else { return }
        let target = PromptViewModel.ArchivedTabMutationTarget(
            stashedTabID: model.stashedID,
            tabID: model.tabID
        )
        performBulkAction(
            .delete,
            origin: .command,
            commandProgressPlacement: .row,
            targets: .init(
                workspaceID: workspaceID,
                activeDeleteTabIDs: [],
                archivedDeleteTargets: [target],
                stashTabIDs: [],
                pinTabIDs: [],
                unpinTabIDs: []
            )
        )
    }

    func handleSelectionGesture(
        _ gesture: AgentSidebarSelectionGesture,
        model: AgentSidebarActiveRowModel
    ) -> AgentSidebarSelectionGestureDisposition {
        guard let agentModeVM else { return .ignored }
        return agentModeVM.handleSidebarSelectionGesture(
            gesture,
            identity: model.identity,
            renderedOrder: renderedSelectionOrder,
            workspaceID: model.workspaceID
        )
    }

    func select(_ model: AgentSidebarActiveRowModel) {
        guard let agentModeVM, let promptManager else { return }
        Task {
            guard let workspace = agentModeVM.workspaceManager?.activeWorkspace, workspace.id == model.workspaceID else { return }
            if !AgentWindowSessionProjection.canPresent(agentModeVM, tabID: model.session.tabID, expectedSessionID: model.session.sessionID),
               agentModeVM.presentRunningSessionTranscript(
                   tabID: model.session.tabID, expectedSessionID: model.session.sessionID, in: workspace
               )
            { return }
            await promptManager.switchComposeTab(model.session.tabID)
        }
    }

    func performSingleBulkAction(_ action: AgentSidebarBulkActionKind, model: AgentSidebarActiveRowModel) {
        guard let workspaceID = model.workspaceID else { return }
        let tabID = model.session.tabID
        performBulkAction(action, origin: .command, commandProgressPlacement: .row, targets: .init(
            workspaceID: workspaceID,
            activeDeleteTabIDs: action == .delete ? [tabID] : [],
            archivedDeleteTargets: [],
            stashTabIDs: action == .stash ? [tabID] : [],
            pinTabIDs: action == .pin ? [tabID] : [],
            unpinTabIDs: action == .unpin ? [tabID] : []
        ))
    }

    func performBulkAction(
        _ action: AgentSidebarBulkActionKind,
        origin: AgentSidebarBulkActionOrigin,
        commandProgressPlacement: AgentSidebarCommandProgressPlacement?,
        targets: AgentModeViewModel.SidebarBulkMutationTargets
    ) {
        guard let agentModeVM, let promptManager else { return }
        Task {
            await agentModeVM.performSidebarBulkAction(
                action,
                origin: origin,
                commandProgressPlacement: commandProgressPlacement,
                targets: targets,
                promptManager: promptManager
            )
        }
    }

    func prepareOversight(_ model: AgentSidebarActiveRowModel) {
        guard let agentModeVM, let sessionID = model.session.sessionID, let workspaceID = model.workspaceID,
              agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
        else { return }
        agentModeVM.prepareSidebarOversightSession(
            tabID: model.session.tabID, sessionID: sessionID, workspaceID: workspaceID
        )
    }

    func setSidebarGroup(_ groupName: String?, for model: AgentSidebarActiveRowModel) {
        guard let agentModeVM, let promptManager, let workspaceID = model.workspaceID,
              agentModeVM.canPerformDirectSidebarCommand(
                  workspaceID: workspaceID, tabID: model.session.tabID,
                  expectedSessionID: model.session.sessionID, prompt: promptManager
              ) else { return }
        AgentSidebarTabOrganizationService.moveSessionToGroup(
            tabID: model.session.tabID,
            groupName: groupName,
            insertIndex: nil,
            orderedGroupTabIDs: groupName.flatMap { renderedRootTabIDsBySection[.group($0)] },
            unpinIfUngrouped: false,
            workspaceID: workspaceID,
            agentModeVM: agentModeVM,
            promptManager: promptManager
        )
    }

    func reorderInSection(_ direction: AgentSidebarReorderDirection, for model: AgentSidebarActiveRowModel) {
        guard let agentModeVM, let promptManager, let workspaceID = model.workspaceID,
              let section = model.containingSection,
              let sectionTabIDs = renderedRootTabIDsBySection[section],
              agentModeVM.canPerformDirectSidebarCommand(
                  workspaceID: workspaceID, tabID: model.session.tabID,
                  expectedSessionID: model.session.sessionID, prompt: promptManager, sourceSection: section
              )
        else { return }
        AgentSidebarTabOrganizationService.reorderSession(
            tabID: model.session.tabID,
            direction: direction,
            in: section,
            displayedSectionTabIDs: sectionTabIDs,
            workspaceID: workspaceID,
            agentModeVM: agentModeVM,
            promptManager: promptManager
        )
    }
}

private struct AgentSidebarPreparationTaskID: Hashable {
    let sessionID: UUID?
    let key: AgentSidebarOversightPreparationKey?
}

/// One active sidebar row whose render identity is its value model.
///
/// `AgentSessionRow` carries many action closures, which SwiftUI cannot compare, so without this
/// wrapper every list re-render re-evaluated every row body: a session switch with hundreds of
/// pinned rows rebuilt hundreds of rows instead of the two whose selection changed (#1373).
/// The AppKit sidebar keeps each mounted occurrence's host stable during a press.
struct AgentSidebarActiveRow: View, Equatable {
    let model: AgentSidebarActiveRowModel
    let actions: AgentSidebarActiveRowActions

    static func == (lhs: AgentSidebarActiveRow, rhs: AgentSidebarActiveRow) -> Bool {
        let equal = lhs.model == rhs.model && lhs.actions === rhs.actions
        #if DEBUG
            if !equal { AgentSidebarRowRenderProbe.onActiveRowModelChange?(lhs.model, rhs.model) }
        #endif
        return equal
    }

    var body: some View {
        #if DEBUG
            let _ = AgentSidebarRowRenderProbe.onActiveRowBody?(model)
        #endif
        let model = model
        let actions = actions
        let session = model.session
        let hasAgentSession = session.sessionID != nil
        let creatorSessionID = model.oversight.creatorSessionID
        let copySessionIDAction: (() -> Bool)? = model.oversight.copySessionIDTarget.map { target in
            { actions.agentModeVM?.copyAgentSessionID(target: target) ?? false }
        }
        // Render the projected facts. Only menu activation and actions need live ownership checks.
        let resolveMenu: (@MainActor () -> AgentSidebarOversightMenuProps?)? = session.sessionID.map { sessionID in
            { @MainActor in actions.agentModeVM?.agentSidebarOversightMenuProps(tabID: session.tabID, expectedSessionID: sessionID) }
        }
        let resolveTargetEndpoint: (@MainActor () -> DomainAgentSessionLinkEndpointIdentity?)? =
            session.sessionID.map { sessionID in
                { @MainActor in
                    actions.agentModeVM?.agentSidebarOversightTargetEndpoint(tabID: session.tabID, expectedSessionID: sessionID)
                }
            }
        let resolveOverseerCandidate: (@MainActor (String) async -> Result<AgentOversightSessionIDResolution, AgentOversightResolutionMessage>)? = {
            raw in
            guard let rowSessionID = session.sessionID, let agentModeVM = actions.agentModeVM else {
                return .failure(AgentOversightResolutionMessage(message: AgentOversightUICopy.oversightUnavailableMessage))
            }
            defer { withExtendedLifetime(agentModeVM) {} }
            return await AgentSessionLinkRuntimeBridge.shared.resolveSidebarOverseerCandidate(rawSessionID: raw, excludingTargetSessionID: rowSessionID)
        }
        let resolveTargetCandidate: (@MainActor (String) async -> Result<AgentOversightSessionIDResolution, AgentOversightResolutionMessage>)? = {
            raw in
            guard let endpoint = resolveTargetEndpoint?(), let agentModeVM = actions.agentModeVM else {
                return .failure(AgentOversightResolutionMessage(message: AgentOversightUICopy.staleSelectionMessage))
            }
            return agentModeVM.resolveSidebarTargetCandidate(rawSessionID: raw, observerEndpoint: endpoint)
        }

        AgentSessionRow(
            title: session.title,
            isActive: model.isActive,
            oversightRole: model.oversight.role,
            creatorSessionID: creatorSessionID,
            creatorDisplayName: model.oversight.creatorDisplayName,
            onOpenCreator: {
                guard let targetSessionID = session.sessionID, let creatorSessionID,
                      actions.agentModeVM?.agentSessionLinkLaneCreatorSessionID(
                          tabID: session.tabID,
                          expectedSessionID: targetSessionID
                      ) == creatorSessionID
                else { return }
                Task { await AgentSidebarCreatorNavigation.openIfAvailable(creatorSessionID) }
            },
            isPinned: session.isPinned,
            showsPinIndicator: model.showsPinIndicator,
            color: session.color,
            onSetColor: { color in
                guard let workspaceID = model.workspaceID else { return }
                actions.agentModeVM?.setSidebarSessionColor(
                    color, workspaceID: workspaceID, tabID: session.tabID, expectedSessionID: session.sessionID
                )
            },
            currentSidebarGroup: session.searchFieldSource.sidebarGroup,
            availableSidebarGroups: model.availableSidebarGroups,
            canMoveUpInSection: model.canMoveUpInSection,
            canMoveDownInSection: model.canMoveDownInSection,
            onSetSidebarGroup: session.depth == 0
                ? { groupName in actions.setSidebarGroup(groupName, for: model) }
                : nil,
            onReorderInSection: session.depth == 0 && (model.canMoveUpInSection || model.canMoveDownInSection)
                ? { direction in actions.reorderInSection(direction, for: model) }
                : nil,
            isMCPControlled: session.isMCPControlled,
            runState: model.runState,
            attentionRunState: model.attentionRunState,
            worktree: session.worktree,
            worktreeMergeAttention: session.worktreeMergeAttention,
            threadDepth: session.depth,
            hasThreadChildren: session.hasThreadChildren,
            isThreadCollapsed: session.isThreadCollapsed,
            hiddenThreadDescendantCount: session.hiddenThreadDescendantCount,
            hiddenThreadDescendantAttentionCount: session.hiddenThreadDescendantAttentionCount,
            onToggleThreadCollapse: session.hasThreadChildren
                ? { actions.agentModeVM?.requestSidebarThreadDisclosureToggle(for: session) }
                : nil,
            isSelected: model.isSelected,
            showsSelectionPresentation: model.showsSelectionPresentation,
            isInteractionEnabled: model.isInteractionEnabled,
            commandProgressKind: model.commandProgressKind,
            onSelectionGesture: { gesture in actions.handleSelectionGesture(gesture, model: model) },
            onSelect: { actions.select(model) },
            onTogglePin: { actions.performSingleBulkAction(session.isPinned ? .unpin : .pin, model: model) },
            onStash: session.canStash ? { actions.performSingleBulkAction(.stash, model: model) } : nil,
            onDelete: {
                guard let workspaceID = model.workspaceID, let agentModeVM = actions.agentModeVM,
                      agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
                else { return }
                #if DEBUG
                    agentModeVM.debugBeginSidebarDeleteRequest(
                        tabID: session.tabID,
                        source: "AgentSessionsSidebarView.rowDelete",
                        reason: "row_delete_confirmation"
                    )
                #endif
                actions.performSingleBulkAction(.delete, model: model)
            },
            onRename: { newName in
                guard let workspaceID = model.workspaceID, let agentModeVM = actions.agentModeVM,
                      agentModeVM.canPerformDirectSidebarCommand(workspaceID: workspaceID)
                else { return }
                agentModeVM.renameSession(tabID: session.tabID, to: newName)
            },
            onDismissAttention: hasAgentSession
                ? {
                    guard let agentModeVM = actions.agentModeVM,
                          agentModeVM.workspaceManager?.activeWorkspaceID == model.workspaceID
                    else { return }
                    agentModeVM.dismissSidebarRunAttention(tabID: session.tabID)
                }
                : nil,
            onCopySessionID: copySessionIDAction,
            resolveReconnect: {
                guard let workspaceID = model.workspaceID, let sessionID = session.sessionID,
                      let vm = actions.agentModeVM else { return nil }
                return AgentReconnectAction.resolve(in: vm, tabID: session.tabID, sessionID: sessionID, workspaceID: workspaceID) { [weak vm] in
                    vm?.canPerformDirectSidebarCommand(workspaceID: workspaceID) == true
                }
            },
            sidebarOversightSummary: model.oversight.summary,
            sidebarOversightTargetEndpoint: model.oversight.targetEndpoint,
            resolveSidebarOversightMenu: resolveMenu,
            prepareSidebarOversightMenu: { actions.prepareOversight(model) },
            sidebarOversightUnavailableReason: session.sessionID == nil
                ? AgentOversightUICopy.oversightAvailableAfterFirstMessage
                : nil,
            resolveSidebarOversightTargetEndpoint: resolveTargetEndpoint,
            onAddSidebarOversight: { observerEndpoint, targetEndpoint in
                await actions.agentModeVM?.addAgentSidebarOversight(
                    observerEndpoint: observerEndpoint,
                    targetEndpoint: targetEndpoint
                ) ?? .failed(message: AgentOversightUICopy.oversightUnavailableMessage)
            },
            onStopSidebarOversight: { observerEndpoint, targetEndpoint, reference in
                await actions.agentModeVM?.stopAgentSidebarOversight(
                    observerEndpoint: observerEndpoint,
                    targetEndpoint: targetEndpoint,
                    expectedReference: reference
                ) ?? .failed(message: AgentOversightUICopy.oversightUnavailableMessage)
            },
            onAddOversightLink: { observerEndpoint, targetEndpoint in
                await actions.agentModeVM?.addAgentOversightLink(
                    observerEndpoint: observerEndpoint,
                    targetEndpoint: targetEndpoint
                ) ?? .failed(message: AgentOversightUICopy.oversightUnavailableMessage)
            },
            resolveOverseerSessionIDCandidate: resolveOverseerCandidate,
            resolveTargetSessionIDCandidate: resolveTargetCandidate,
            onOpenLinkedSession: { endpoint in
                Task {
                    await AppDeepLinkRouter.shared.route(
                        agentSession: AgentSessionDeepLinkRoute(
                            windowID: endpoint.windowID,
                            workspaceID: endpoint.workspaceID,
                            tabID: endpoint.tabID,
                            sessionID: endpoint.sessionID
                        ),
                        canReadRunningTranscript: true
                    )
                }
            },
            sessionIDCopyAction: .systemClipboard(sessionID: session.sessionID) { sessionID in
                actions.isCurrentRowSessionID(sessionID, tabID: session.tabID, workspaceID: model.workspaceID)
            }
        )
        // Re-keyed on the preparation preconditions, not just the ID: hydration settling later must
        // retry preparation even when the session ID never changes.
        .task(id: AgentSidebarPreparationTaskID(sessionID: session.sessionID, key: model.oversight.preparationKey)) {
            guard model.oversight.preparationKey != nil else { return }
            actions.prepareOversight(model)
        }
    }
}

/// Value-type render identity for one archived sidebar row. Carries only the rendered metadata
/// (not full `ComposeTabState` prompt/selection payloads) so equality stays O(1) and SwiftUI skips
/// diffing unchanged archived rows just like active rows.
struct AgentSidebarArchivedRowModel: Equatable {
    let stashedID: UUID
    let tabID: UUID
    let title: String
    let isPinned: Bool
    let workspaceID: UUID?
    let sessionID: UUID?
    let creatorSessionID: UUID?
    let creatorDisplayName: String?
    let isSelected: Bool
    let showsSelectionPresentation: Bool
    let isInteractionEnabled: Bool
    let commandProgressKind: AgentSidebarBulkActionKind?
    let metrics: AgentStashedSessionRowMetrics

    var identity: AgentSidebarSelectionIdentity {
        .archived(stashedTabID: stashedID, tabID: tabID)
    }
}

struct AgentSidebarArchivedRow: View, Equatable {
    let stashed: StashedTab
    let model: AgentSidebarArchivedRowModel
    let actions: AgentSidebarActiveRowActions

    static func == (lhs: AgentSidebarArchivedRow, rhs: AgentSidebarArchivedRow) -> Bool {
        lhs.model == rhs.model && lhs.actions === rhs.actions
    }

    var body: some View {
        let model = model
        let actions = actions
        AgentStashedSessionRow(
            stashed: stashed,
            createdByLabel: model.creatorDisplayName,
            onOpenCreator: { actions.openArchivedCreator(model) },
            isSelected: model.isSelected,
            showsSelectionPresentation: model.showsSelectionPresentation,
            isInteractionEnabled: model.isInteractionEnabled,
            commandProgressKind: model.commandProgressKind,
            onSelectionGesture: { gesture in
                actions.handleArchivedSelectionGesture(gesture, model: model)
            },
            onRestore: { actions.restoreArchived(model) },
            onDelete: { actions.deleteArchived(model) },
            sessionIDCopyAction: .systemClipboard(sessionID: model.sessionID),
            metrics: model.metrics
        )
    }
}
