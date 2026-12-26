import Foundation
import Observation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
#if DEBUG
    import Combine
#endif

/// Filter tabs above the session list. `.all` is the unfiltered sidebar; the others narrow the same
/// list to matching sessions (plus their parent rows for context).
enum AgentSidebarTab: String, CaseIterable, Identifiable {
    // Display order: the default, then state and curation filters, then Overseers, which is a
    // different axis (what a session is, not what state it is in).
    case all
    case active
    case pinned
    case overseers

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .all: "All"
        case .pinned: "Pinned"
        case .active: "Active"
        case .overseers: "Overseers"
        }
    }

    var emptyTitle: String {
        switch self {
        case .all: "No sessions"
        case .pinned: "No pinned sessions"
        case .active: "Nothing running or waiting on you"
        case .overseers: "No sessions are overseeing others"
        }
    }

    /// What the tab lists, in the user's terms. Shown as the tab's tooltip.
    var helpText: String {
        switch self {
        case .all: "Every session in this workspace"
        case .pinned: "Sessions you pinned"
        case .active: "Running now, waiting on you, or failed while you were away"
        case .overseers: "Sessions overseeing others, grouped with the sessions they oversee"
        }
    }

    /// Names the scope search applies to, so the field shows what it will narrow.
    var searchPlaceholder: String {
        switch self {
        case .all: "Search sessions\u{2026}"
        case .pinned: "Search pinned\u{2026}"
        case .active: "Search active\u{2026}"
        case .overseers: "Search overseers\u{2026}"
        }
    }

    /// What the collapse control folds in this tab.
    var collapsibleNoun: String {
        self == .overseers ? "overseer groups" : "sub-agent threads"
    }
}

struct AgentSessionSidebarSnapshot: Equatable {
    var searchText: String
    var sidebarTab: AgentSidebarTab = .all
    var sortConfig: AgentSidebarSortConfiguration = .default
    var visibleSessionCount: Int
    var archivedVisibleSessionCount: Int
    var collapsedThreadKeys: Set<AgentSidebarThreadKey> = []
    /// Collapsed sidebar sections (Pinned, custom groups, date buckets, overseer sections).
    /// Presentation-only, like thread collapse; the list projection reads it so selection order
    /// matches what is shown.
    var collapsedSections: Set<AgentSidebarSectionID> = [.archived]
    var calendarDay = Calendar.current.startOfDay(for: Date())
    /// Convenience projection of collapsed custom group names.
    var collapsedSidebarGroups: Set<String> {
        Set(collapsedSections.compactMap(\.groupName))
    }

    /// Thread keys that have already received one-shot default collapse handling
    /// during this view-model lifetime. Explicit user expand/collapse actions
    /// and Expand All mark keys handled so later renders do not immediately
    /// re-collapse them by default.
    var defaultCollapsedThreadKeysHandled: Set<AgentSidebarThreadKey> = []
    /// Per-tab "unseen" run-state attention. Populated when a session's run
    /// transitions to a user-relevant state (completed / failed / waiting) in
    /// the background — i.e. while the user is looking at a different tab —
    /// and cleared once the user opens, resumes, or explicitly dismisses the
    /// badge on that row. Persists across sidebar re-renders but never to
    /// disk; ephemeral per `AgentModeViewModel` instance.
    var attentionRunStateByTabID: [UUID: AgentSessionRunState] = [:]
    /// Deterministic mark time for each unseen-attention badge. Kept in lockstep
    /// with `attentionRunStateByTabID` and intentionally not persisted.
    var attentionMarkedAtByTabID: [UUID: Date] = [:]
    var revision: Int = 0
    var rowContentRevision: Int = 0
}

@MainActor
@Observable
final class AgentSessionSidebarUIStore {
    @ObservationIgnored var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    #if DEBUG
        @ObservationIgnored private let snapshotUpdatesForTesting = PassthroughSubject<AgentSessionSidebarSnapshot, Never>()
    #endif
    private(set) var snapshot = AgentSessionSidebarSnapshot(
        searchText: "",
        visibleSessionCount: AgentModeViewModel.sessionSidebarPageSize,
        archivedVisibleSessionCount: AgentModeViewModel.sessionSidebarArchivedPageSize
    ) {
        didSet {
            #if DEBUG
                snapshotUpdatesForTesting.send(snapshot)
            #endif
        }
    }

    private(set) var selectionState = AgentSidebarSelectionState()

    #if DEBUG
        func observeSnapshotsForTesting(
            emitCurrent: Bool = true,
            _ observer: @escaping (AgentSessionSidebarSnapshot) -> Void
        ) -> AnyCancellable {
            if emitCurrent {
                return snapshotUpdatesForTesting.prepend(snapshot).sink(receiveValue: observer)
            }
            return snapshotUpdatesForTesting.sink(receiveValue: observer)
        }
    #endif

    func update(searchText: String, visibleSessionCount: Int, archivedVisibleSessionCount: Int) {
        var next = snapshot
        next.searchText = searchText
        next.visibleSessionCount = visibleSessionCount
        next.archivedVisibleSessionCount = archivedVisibleSessionCount
        _ = publish(
            next,
            eventName: "sessionSidebar",
            force: false,
            affectsRowContent: false
        )
    }

    func setSidebarTab(_ tab: AgentSidebarTab) {
        var next = snapshot
        next.sidebarTab = tab
        _ = publish(next, eventName: "sessionSidebar.tab", force: false, affectsRowContent: false)
    }

    func updateCalendarDay(_ date: Date) {
        var next = snapshot
        next.calendarDay = Calendar.current.startOfDay(for: date)
        _ = publish(next, eventName: "sessionSidebar.day", force: false, affectsRowContent: false)
    }

    func setSortConfig(_ config: AgentSidebarSortConfiguration) {
        var next = snapshot
        next.sortConfig = config
        _ = publish(next, eventName: "sessionSidebar.sort", force: false, affectsRowContent: false)
    }

    func setSortMode(_ mode: AgentSidebarSortMode) {
        var next = snapshot
        if next.sortConfig.mode != mode {
            next.sortConfig = AgentSidebarSortConfiguration(mode: mode, isReversed: false)
        }
        _ = publish(next, eventName: "sessionSidebar.sortMode", force: false, affectsRowContent: false)
    }

    func setSortReversed(_ reversed: Bool) {
        var next = snapshot
        next.sortConfig.isReversed = next.sortConfig.mode.supportsDirection && reversed
        _ = publish(next, eventName: "sessionSidebar.sortDirection", force: false, affectsRowContent: false)
    }

    func handleSelectionGesture(
        _ gesture: AgentSidebarSelectionGesture,
        identity: AgentSidebarSelectionIdentity,
        renderedOrder: [AgentSidebarSelectionIdentity],
        workspaceID: UUID
    ) -> AgentSidebarSelectionGestureDisposition {
        var next = selectionState
        let disposition = next.handle(
            gesture,
            identity: identity,
            renderedOrder: renderedOrder,
            workspaceID: workspaceID
        )
        publishSelection(next, eventName: "sessionSidebar.selection.gesture")
        return disposition
    }

    func selectAll(renderedOrder: [AgentSidebarSelectionIdentity], workspaceID: UUID) {
        var next = selectionState
        next.selectAll(renderedOrder: renderedOrder, workspaceID: workspaceID)
        publishSelection(next, eventName: "sessionSidebar.selection.selectAll")
    }

    func clearSelection() {
        var next = selectionState
        next.clear()
        publishSelection(next, eventName: "sessionSidebar.selection.clear")
    }

    func reconcileSelection(renderedOrder: [AgentSidebarSelectionIdentity], workspaceID: UUID?) {
        var next = selectionState
        next.reconcile(renderedOrder: renderedOrder, workspaceID: workspaceID)
        publishSelection(next, eventName: "sessionSidebar.selection.reconcile")
    }

    func beginBulkAction(
        kind: AgentSidebarBulkActionKind,
        origin: AgentSidebarBulkActionOrigin,
        presentationTargets: Set<AgentSidebarSelectionIdentity>,
        commandProgressPlacement: AgentSidebarCommandProgressPlacement?,
        workspaceID: UUID
    ) -> UUID? {
        guard selectionState.inFlightAction == nil, !presentationTargets.isEmpty else { return nil }
        switch origin {
        case .selection:
            guard commandProgressPlacement == nil,
                  selectionState.workspaceID == workspaceID,
                  !selectionState.selectedIdentities.isEmpty,
                  presentationTargets.isSubset(of: selectionState.selectedIdentities)
            else { return nil }
        case .command:
            guard selectionState.selectedIdentities.isEmpty,
                  let commandProgressPlacement
            else { return nil }
            switch commandProgressPlacement {
            case .row:
                guard presentationTargets.count == 1 else { return nil }
            case .archivedHeader:
                guard kind == .delete,
                      presentationTargets.allSatisfy({ identity in
                          if case .archived = identity { return true }
                          return false
                      })
                else { return nil }
            }
        }

        let token = UUID()
        var next = selectionState
        next.workspaceID = workspaceID
        next.notice = nil
        next.inFlightAction = AgentSidebarBulkActionOperation(
            token: token,
            workspaceID: workspaceID,
            kind: kind,
            origin: origin,
            presentationTargets: presentationTargets,
            commandProgressPlacement: commandProgressPlacement
        )
        next.revision &+= 1
        publishSelection(next, eventName: "sessionSidebar.selection.bulkBegin")
        return token
    }

    func isCurrentBulkAction(token: UUID, workspaceID: UUID) -> Bool {
        selectionState.inFlightAction?.token == token
            && selectionState.inFlightAction?.workspaceID == workspaceID
    }

    func retireCommandRowProgress(
        token: UUID,
        forRemovedTabIDs tabIDs: Set<UUID>,
        workspaceID: UUID
    ) {
        guard !tabIDs.isEmpty,
              var operation = selectionState.inFlightAction,
              operation.token == token,
              operation.origin == .command,
              operation.commandProgressPlacement == .row,
              operation.workspaceID == workspaceID,
              !operation.commandRowProgressRetired,
              operation.presentationTargets.contains(where: { tabIDs.contains($0.tabID) })
        else { return }

        operation.commandRowProgressRetired = true
        var next = selectionState
        next.inFlightAction = operation
        next.revision &+= 1
        publishSelection(next, eventName: "sessionSidebar.selection.commandRowProgressRetired")
    }

    func finishBulkAction(token: UUID, workspaceID: UUID, notice: AgentSidebarBulkActionNotice?) {
        guard isCurrentBulkAction(token: token, workspaceID: workspaceID) else { return }
        var next = selectionState
        next.inFlightAction = nil
        if next.selectedIdentities.isEmpty { next.workspaceID = nil }
        next.notice = notice
        next.revision &+= 1
        publishSelection(next, eventName: "sessionSidebar.selection.bulkFinish")
    }

    func invalidateSelectionForWorkspaceChange() {
        var next = AgentSidebarSelectionState()
        next.revision = selectionState.revision &+ 1
        publishSelection(next, eventName: "sessionSidebar.selection.workspaceChange")
    }

    func dismissBulkActionNotice() {
        guard selectionState.notice != nil else { return }
        var next = selectionState
        next.notice = nil
        next.revision &+= 1
        publishSelection(next, eventName: "sessionSidebar.selection.noticeDismiss")
    }

    func isThreadCollapsed(_ key: AgentSidebarThreadKey) -> Bool {
        snapshot.collapsedThreadKeys.contains(key)
    }

    func setThreadCollapsed(_ collapsed: Bool, for key: AgentSidebarThreadKey) {
        var next = snapshot
        if collapsed {
            next.collapsedThreadKeys.insert(key)
        } else {
            next.collapsedThreadKeys.remove(key)
        }
        next.defaultCollapsedThreadKeysHandled.insert(key)
        // Thread collapse is presentation-only: `sidebarRowsApplyingThreadCollapse`
        // applies it to already-built rows, and `build()` never reads collapse
        // state. The projection cache key carries the whole snapshot, so the
        // collapsed list still re-projects without rebuilding rows.
        _ = publish(
            next,
            eventName: "sessionSidebar.threadCollapse",
            force: false,
            affectsRowContent: false
        )
    }

    func toggleThreadCollapse(_ key: AgentSidebarThreadKey) {
        setThreadCollapsed(!isThreadCollapsed(key), for: key)
    }

    func toggleGroupCollapsed(_ group: String) {
        toggleSectionCollapsed(.group(group))
    }

    func toggleSectionCollapsed(_ section: AgentSidebarSectionID) {
        var next = snapshot
        if next.collapsedSections.remove(section) == nil {
            next.collapsedSections.insert(section)
        }
        _ = publish(
            next,
            eventName: "sessionSidebar.sectionCollapse",
            force: false,
            affectsRowContent: false
        )
    }

    func setSectionCollapsed(_ collapsed: Bool, for section: AgentSidebarSectionID) {
        var next = snapshot
        if collapsed {
            next.collapsedSections.insert(section)
        } else {
            next.collapsedSections.remove(section)
        }
        _ = publish(
            next,
            eventName: "sessionSidebar.sectionCollapse.set",
            force: false,
            affectsRowContent: false
        )
    }

    func setCollapsedSections(_ sections: Set<AgentSidebarSectionID>) {
        var next = snapshot
        next.collapsedSections = sections
        _ = publish(
            next,
            eventName: "sessionSidebar.sectionCollapse.replace",
            force: false,
            affectsRowContent: false
        )
    }

    func collapseSections(_ sections: [AgentSidebarSectionID]) {
        var next = snapshot
        next.collapsedSections.formUnion(sections)
        _ = publish(
            next,
            eventName: "sessionSidebar.sectionCollapse.collapseAll",
            force: false,
            affectsRowContent: false
        )
    }

    func expandSections(_ sections: [AgentSidebarSectionID]) {
        var next = snapshot
        next.collapsedSections.subtract(sections)
        _ = publish(
            next,
            eventName: "sessionSidebar.sectionCollapse.expandAll",
            force: false,
            affectsRowContent: false
        )
    }

    func clearCollapsedThreads() {
        var next = snapshot
        next.collapsedThreadKeys.removeAll()
        _ = publish(
            next,
            eventName: "sessionSidebar.threadCollapse.clear",
            force: false,
            affectsRowContent: false
        )
    }

    /// Unfolds only `eligibleKeys`, so expanding one tab leaves folds made in the other tabs alone.
    func expandAllSidebarThreads(eligibleKeys: [AgentSidebarThreadKey]) {
        var next = snapshot
        next.collapsedThreadKeys.subtract(eligibleKeys)
        next.defaultCollapsedThreadKeysHandled.formUnion(eligibleKeys)
        _ = publish(
            next,
            eventName: "sessionSidebar.threadCollapse.expandAll",
            force: false,
            affectsRowContent: false
        )
    }

    func seedDefaultCollapsedThreads(eligibleKeys: [AgentSidebarThreadKey]) {
        let newKeys = eligibleKeys.filter { !snapshot.defaultCollapsedThreadKeysHandled.contains($0) }
        guard !newKeys.isEmpty else { return }
        var next = snapshot
        next.collapsedThreadKeys.formUnion(newKeys)
        next.defaultCollapsedThreadKeysHandled.formUnion(newKeys)
        _ = publish(
            next,
            eventName: "sessionSidebar.threadCollapse.seedDefaults",
            force: false,
            affectsRowContent: false
        )
    }

    // MARK: - Run-state attention

    /// States that should be rendered as persistent background-attention badges.
    /// `.running` is handled by the current run-state indicator, not by attention;
    /// `.idle` and `.cancelled` never raise attention.
    static func isAttentionEligible(_ state: AgentSessionRunState) -> Bool {
        switch state {
        case .completed, .failed,
             .waitingForUser, .waitingForQuestion, .waitingForApproval:
            true
        case .idle, .running, .cancelled:
            false
        }
    }

    /// Unseen states that keep a session in the Active tab because it still needs the user. An unseen
    /// completion keeps its badge on the row, but it is finished work rather than activity.
    static func needsUser(_ state: AgentSessionRunState) -> Bool {
        switch state {
        case .failed, .waitingForUser, .waitingForQuestion, .waitingForApproval:
            true
        case .idle, .running, .completed, .cancelled:
            false
        }
    }

    /// Stored attention state for a tab, if any.
    func attentionRunState(for tabID: UUID) -> AgentSessionRunState? {
        snapshot.attentionRunStateByTabID[tabID]
    }

    /// Time when the current unseen-attention state was first marked.
    func attentionMarkedAt(for tabID: UUID) -> Date? {
        snapshot.attentionMarkedAtByTabID[tabID]
    }

    /// Mark a tab as having unseen attention-worthy run state. No-op for
    /// states that are not attention-eligible, or when the stored state is
    /// already identical.
    @discardableResult
    func markRunStateAttention(
        tabID: UUID,
        state: AgentSessionRunState,
        markedAt: Date = Date()
    ) -> Bool {
        guard Self.isAttentionEligible(state) else { return false }
        if snapshot.attentionRunStateByTabID[tabID] == state { return false }
        var next = snapshot
        next.attentionRunStateByTabID[tabID] = state
        next.attentionMarkedAtByTabID[tabID] = markedAt
        // Attention badges are read by the row view and by the collapsed-descendant
        // count in `sidebarRowsApplyingThreadCollapse`, both downstream of `build()`.
        return publish(
            next,
            eventName: "sessionSidebar.attention.mark",
            force: false,
            affectsRowContent: false
        )
    }

    /// Clear the unseen-attention badge for a single tab.
    @discardableResult
    func clearRunStateAttention(tabID: UUID) -> Bool {
        guard snapshot.attentionRunStateByTabID[tabID] != nil else { return false }
        var next = snapshot
        next.attentionRunStateByTabID.removeValue(forKey: tabID)
        next.attentionMarkedAtByTabID.removeValue(forKey: tabID)
        return publish(
            next,
            eventName: "sessionSidebar.attention.clear",
            force: false,
            affectsRowContent: false
        )
    }

    /// Clear attention for a batch of tabs (e.g. closing tabs).
    @discardableResult
    func clearRunStateAttention(for tabIDs: Set<UUID>) -> Bool {
        guard !tabIDs.isEmpty else { return false }
        var next = snapshot
        var changed = false
        for tabID in tabIDs {
            if next.attentionRunStateByTabID.removeValue(forKey: tabID) != nil {
                changed = true
            }
            if next.attentionMarkedAtByTabID.removeValue(forKey: tabID) != nil {
                changed = true
            }
        }
        guard changed else { return false }
        return publish(
            next,
            eventName: "sessionSidebar.attention.clearBatch",
            force: false,
            affectsRowContent: false
        )
    }

    /// Forced republish used by `syncSidebarUIState(refresh:reason:)` after its
    /// content fingerprint has already proven that sidebar-visible content
    /// changed. This is the one path that legitimately invalidates row content.
    func refresh() {
        _ = publish(
            snapshot,
            eventName: "sessionSidebar.refresh",
            force: true,
            affectsRowContent: true
        )
    }

    private func publishSelection(_ next: AgentSidebarSelectionState, eventName: String) {
        guard next != selectionState else { return }
        selectionState = next
        #if DEBUG
            perfRecorder.recordStoreUpdate(
                eventName,
                published: true,
                details: [
                    "revision": String(next.revision),
                    "selectedCount": String(next.selectedIdentities.count),
                    "hasAnchor": String(next.anchor != nil),
                    "inFlightKind": next.inFlightAction?.kind.rawValue ?? "none",
                    "inFlightTargetCount": String(next.inFlightAction?.targetCount ?? 0),
                    "inFlightRowProgressRetired": String(next.inFlightAction?.commandRowProgressRetired ?? false),
                    "inFlightPlacement": next.inFlightAction?.commandProgressPlacement.map {
                        switch $0 {
                        case .row: "row"
                        case .archivedHeader: "archivedHeader"
                        }
                    } ?? "none",
                    "inFlightOrigin": next.inFlightAction.map {
                        switch $0.origin {
                        case .selection: "selection"
                        case .command: "command"
                        }
                    } ?? "none"
                ]
            )
        #endif
    }

    /// Publishes the next snapshot if it differs from the current one (or if
    /// `force` is true). Returns whether a new revision was emitted so callers
    /// can fall back to their own refresh path when nothing changed.
    ///
    /// `affectsRowContent` is intentionally required rather than defaulted.
    /// `rowContentRevision` is the only content term of
    /// `SidebarSessionRowsCacheKey`, so bumping it discards every built row and
    /// forces a full O(sessions) rebuild. A permissive default previously made
    /// over-invalidation the accidental path for presentation-only state such as
    /// thread collapse and attention badges; requiring the argument forces each
    /// new call site to decide deliberately.
    @discardableResult
    private func publish(
        _ proposedSnapshot: AgentSessionSidebarSnapshot,
        eventName: String,
        force: Bool,
        affectsRowContent: Bool
    ) -> Bool {
        var next = proposedSnapshot
        guard force || next != snapshot else {
            #if DEBUG
                perfRecorder.recordStoreUpdate("sessionSidebar", published: false)
            #endif
            return false
        }
        next.revision &+= 1
        if affectsRowContent { next.rowContentRevision &+= 1 }
        snapshot = next
        #if DEBUG
            perfRecorder.recordStoreUpdate(
                eventName,
                published: true,
                details: [
                    "revision": String(snapshot.revision),
                    "visibleSessionCount": String(snapshot.visibleSessionCount),
                    "collapsedThreadCount": String(snapshot.collapsedThreadKeys.count),
                    "attentionCount": String(snapshot.attentionRunStateByTabID.count)
                ]
            )
        #endif
        return true
    }
}
