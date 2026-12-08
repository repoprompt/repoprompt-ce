import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

/// Internal mode for the Agent Session Switcher HUD.
enum AgentNavigationHUDMode: String, Equatable, CaseIterable, Identifiable {
    case currentWindow
    case allAgents

    var id: String {
        rawValue
    }

    var title: String {
        "Agent Session Switcher"
    }

    var scopeTitle: String {
        switch self {
        case .currentWindow:
            "This Window"
        case .allAgents:
            "All Agents"
        }
    }

    var emptyTitle: String {
        switch self {
        case .currentWindow:
            "No Agent sessions in this window"
        case .allAgents:
            "No active or recent Agent sessions"
        }
    }
}

enum AgentNavigationHUDNotificationUserInfoKey {
    static let windowID = "windowID"
    static let mode = "mode"
    static let resultIndex = "resultIndex"
    static let handledRequest = "handledRequest"
    static let eventTimestamp = "eventTimestamp"
}

/// Coalesces exact event deliveries, not wall-clock receipts. A slow main-actor build
/// cannot turn a duplicate into a second toggle, and fast distinct presses still work.
struct AgentNavigationHUDCommandDeduplicator {
    private struct EventIdentity: Equatable {
        let mode: AgentNavigationHUDMode
        let timestamp: TimeInterval
    }

    /// Bound window-lifetime storage, without assuming main-actor Tasks arrive in
    /// timestamp order or using a receipt-time debounce that absorbs real presses.
    private var recentEvents: [EventIdentity] = []

    mutating func isDuplicate(mode: AgentNavigationHUDMode, eventTimestamp: TimeInterval?) -> Bool {
        guard let eventTimestamp, eventTimestamp.isFinite else { return false }
        let event = EventIdentity(mode: mode, timestamp: eventTimestamp)
        guard !recentEvents.contains(event) else { return true }
        recentEvents.append(event)
        if recentEvents.count > 32 { recentEvents.removeFirst() }
        return false
    }
}

enum AgentNavigationHUDRoleFilter: String, CaseIterable, Identifiable {
    case all
    case overseers
    case overseen

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .all: "All"
        case .overseers: "Overseers"
        case .overseen: "Overseen"
        }
    }

    var symbol: String? {
        switch self {
        case .all: nil
        case .overseers: "eye.fill"
        case .overseen: "eye"
        }
    }

    func includes(_ item: AgentNavigationHUDItem) -> Bool {
        switch self {
        case .all: true
        case .overseers: !item.isArchived && item.overseenSessionCount > 0
        case .overseen: !item.isArchived && item.isOverseen
        }
    }
}

final class AgentNavigationHUDHandledRequest {
    var handled = false
}

struct AgentNavigationHUDItem: Identifiable, Equatable {
    var id: String {
        "\(windowID):\(tabID.uuidString)"
    }

    let windowID: Int
    let workspaceID: UUID
    let tabID: UUID
    let sessionID: UUID?
    let title: String
    let workspaceTitle: String
    let windowTitle: String
    let parentSessionID: UUID?
    let depth: Int
    let subagentCount: Int
    let subagentAttentionCount: Int
    let overseenSessionCount: Int
    let isOverseen: Bool
    let isActiveTab: Bool
    let runState: AgentSessionRunState?
    let attentionState: AgentSessionRunState?
    let attentionMarkedAt: Date?
    let activityDate: Date
    let worktree: AgentWorktreeIndicator?
    let worktreeLabel: String?
    let mergeAttention: AgentWorktreeMergeAttention?
    let mergeLabel: String?
    let isMCPControlled: Bool
    let isArchived: Bool
    /// Keep raw sources on the empty-query path. The HUD VM memoizes normalization
    /// only when searching; ordinary opening/filtering never pays ICU folding cost.
    let searchFieldSource: AgentSessionSearchFieldSource
    let archivedSearchFields: AgentSessionSearchFields?

    var searchFields: AgentSessionSearchFields {
        let base = archivedSearchFields ?? AgentModeSidebarSessionBuilder.searchFields(source: searchFieldSource)
        return AgentSessionSearchFields(
            fields: base.fields + AgentSessionSearchFields(
                title: nil,
                primary: [workspaceTitle, windowTitle],
                status: [attentionState?.searchLabel, runState?.searchLabel, mergeLabel == nil ? nil : "merge", isArchived ? "archived" : nil],
                worktree: [mergeLabel],
                secondary: [
                    depth > 0 ? "sub-agent" : nil, subagentCount > 0 ? "subagents" : nil,
                    overseenSessionCount > 0 ? "overseer" : nil,
                    overseenSessionCount > 0 ? "overseeing" : nil,
                    isOverseen ? "overseen" : nil,
                    isArchived ? "stashed" : nil, isArchived ? "restorable" : nil
                ],
                identifier: [workspaceID.uuidString]
            ).fields
        ).withFacets(isPinned: base.isPinned, group: base.normalizedGroup)
    }

    var isSubagent: Bool {
        depth > 0
    }

    var displayDepth: Int {
        min(depth, AgentNavigationHUDSnapshotBuilder.maxVisibleDepth)
    }

    var hasHiddenSubagentAttention: Bool {
        subagentAttentionCount > 0
    }

    var subagentChipLabel: String? {
        guard subagentCount > 0 else { return nil }
        return subagentCount == 1 ? "1 sub-agent" : "\(subagentCount) sub-agents"
    }

    var latestActivityAt: Date {
        [attentionMarkedAt, activityDate].compactMap(\.self).max() ?? activityDate
    }

    var effectiveStatusState: AgentSessionRunState? {
        if runState == .running { return .running }
        return attentionState ?? runState
    }

    var isUnseenAttention: Bool {
        guard let attentionState else { return false }
        if runState == .running { return false }
        return Self.isAttentionEligible(attentionState)
    }

    var statusLabel: String? {
        if let attentionState {
            return Self.label(for: attentionState)
        }
        guard let runState, runState != .idle else { return nil }
        return Self.label(for: runState)
    }

    var accessibilityStatusText: String {
        var parts: [String] = []
        if let statusLabel { parts.append(statusLabel) }
        if overseenSessionCount > 0 { parts.append("Overseeing \(overseenSessionCount)") }
        if isOverseen { parts.append("Overseen by another session") }
        if isArchived { parts.append("Archived") }
        if isMCPControlled { parts.append("MCP controlled") }
        if let worktreeLabel { parts.append("worktree \(worktreeLabel)") }
        if let mergeLabel { parts.append("merge ready to \(mergeLabel)") }
        return parts.joined(separator: ", ")
    }

    private static func isAttentionEligible(_ state: AgentSessionRunState) -> Bool {
        switch state {
        case .completed, .failed,
             .waitingForUser, .waitingForQuestion, .waitingForApproval:
            true
        case .idle, .running, .cancelled:
            false
        }
    }

    private static func label(for state: AgentSessionRunState) -> String {
        switch state {
        case .idle: "Idle"
        case .running: "Running"
        case .waitingForUser: "Needs input"
        case .waitingForQuestion: "Question"
        case .waitingForApproval: "Approval"
        case .completed: "Done"
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        }
    }
}

struct AgentNavigationHUDSnapshot: Equatable {
    let mode: AgentNavigationHUDMode
    let title: String
    let items: [AgentNavigationHUDItem]
}

enum AgentNavigationHUDSnapshotBuilder {
    static let allAgentsCap = 50
    static let maxVisibleDepth = 2

    @MainActor
    static func currentWindowSnapshot(
        windowState: WindowState,
        mode: AgentNavigationHUDMode = .currentWindow
    ) -> AgentNavigationHUDSnapshot {
        AgentNavigationHUDSnapshot(
            mode: mode,
            title: mode.title,
            items: currentWindowItems(windowState: windowState)
        )
    }

    @MainActor
    static func allAgentsSnapshot(currentWindow: WindowState? = nil, now: Date = Date(), includeArchived: Bool = false) -> AgentNavigationHUDSnapshot {
        allAgentsSnapshot(windows: WindowStatesManager.shared.allWindows, currentWindow: currentWindow, now: now, includeArchived: includeArchived)
    }

    @MainActor
    static func allAgentsSnapshot(
        windows: [WindowState],
        currentWindow: WindowState? = nil,
        now: Date = Date(),
        includeArchived: Bool = false
    ) -> AgentNavigationHUDSnapshot {
        let liveRows = windows
            .filter { !$0.isClosing }
            .flatMap { currentWindowItems(windowState: $0) }
        let archivedRows = includeArchived ? (currentWindow.map(currentWorkspaceArchivedItems(windowState:)) ?? []) : []
        // Archived rows deliberately bypass the live 24h inclusion filter; they are search-only.
        return AgentNavigationHUDSnapshot(
            mode: .allAgents,
            title: AgentNavigationHUDMode.allAgents.title,
            items: allAgentsSorted(liveRows, now: now) + archivedRows
        )
    }

    static func currentWindowItems(
        rows: [AgentModeViewModel.SidebarSession],
        currentTabID: UUID?,
        windowID: Int,
        workspaceID: UUID,
        workspaceTitle: String,
        windowTitle: String,
        runStateByTabID: [UUID: AgentSessionRunState] = [:],
        attentionRunStateByTabID: [UUID: AgentSessionRunState] = [:],
        attentionMarkedAtByTabID: [UUID: Date] = [:],
        oversightRoleByTabID: [UUID: (overseeingCount: Int, isOverseen: Bool)] = [:],
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) -> [AgentNavigationHUDItem] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
            defer {
                perfRecorder.durationEvent("hud.snapshot.items", startMS: startMS, fields: ["rowCount": String(rows.count)])
            }
        #endif
        let rootDescendantCounts = descendantCountsByRootTabID(
            rows: rows,
            attentionRunStateByTabID: attentionRunStateByTabID
        )
        return rows.map { row in
            let descendantCounts = rootDescendantCounts[row.tabID] ?? (count: 0, attentionCount: 0)
            let runState = runStateByTabID[row.tabID]
            let attentionState = attentionRunStateByTabID[row.tabID]
            let mergeLabel = row.worktreeMergeAttention?.targetLabel
            let role = oversightRoleByTabID[row.tabID] ?? (overseeingCount: 0, isOverseen: false)
            return AgentNavigationHUDItem(
                windowID: windowID,
                workspaceID: workspaceID,
                tabID: row.tabID,
                sessionID: row.sessionID,
                title: row.title,
                workspaceTitle: workspaceTitle,
                windowTitle: windowTitle,
                parentSessionID: row.parentSessionID,
                depth: row.depth,
                subagentCount: row.depth == 0 ? descendantCounts.count : 0,
                subagentAttentionCount: row.depth == 0 ? descendantCounts.attentionCount : 0,
                overseenSessionCount: role.overseeingCount,
                isOverseen: role.isOverseen,
                isActiveTab: row.tabID == currentTabID,
                runState: runState,
                attentionState: attentionState,
                attentionMarkedAt: attentionMarkedAtByTabID[row.tabID],
                activityDate: row.threadActivityDate ?? row.lastUserMessageAt ?? row.activityDate,
                worktree: row.worktree,
                worktreeLabel: row.worktree?.label,
                mergeAttention: row.worktreeMergeAttention,
                mergeLabel: mergeLabel,
                isMCPControlled: row.isMCPControlled,
                isArchived: false,
                searchFieldSource: row.searchFieldSource,
                archivedSearchFields: nil
            )
        }
    }

    private static func descendantCountsByRootTabID(
        rows: [AgentModeViewModel.SidebarSession],
        attentionRunStateByTabID: [UUID: AgentSessionRunState]
    ) -> [UUID: (count: Int, attentionCount: Int)] {
        var counts: [UUID: (count: Int, attentionCount: Int)] = [:]
        var currentRootTabID: UUID?
        for row in rows {
            if row.depth == 0 {
                currentRootTabID = row.tabID
                continue
            }
            guard let currentRootTabID else { continue }
            var current = counts[currentRootTabID] ?? (count: 0, attentionCount: 0)
            current.count += 1
            if attentionRunStateByTabID[row.tabID] != nil {
                current.attentionCount += 1
            }
            counts[currentRootTabID] = current
        }
        return counts
    }

    @MainActor
    private static func currentWorkspaceArchivedItems(windowState: WindowState) -> [AgentNavigationHUDItem] {
        guard let workspace = windowState.workspaceManager.activeWorkspace,
              !workspace.isSystemWorkspace
        else { return [] }

        let agentModeVM = windowState.agentModeViewModel
        return agentModeVM.archivedHUDSessionDescriptors(workspace.stashedTabs).map { descriptor in
            let stashed = descriptor.stashedTab
            let entry = descriptor.entry
            let title = AgentSessionRestoreSupport.normalizedSessionTitle(entry?.name ?? stashed.tab.name)
            let runState = entry.flatMap { AgentSessionRunState(rawValue: $0.lastRunStateRaw ?? "") }
            return AgentNavigationHUDItem(
                windowID: windowState.windowID,
                workspaceID: workspace.id,
                tabID: stashed.tab.id,
                sessionID: stashed.tab.activeAgentSessionID ?? entry?.id,
                title: title,
                workspaceTitle: workspace.name,
                windowTitle: windowState.displayedWindowTitle,
                parentSessionID: entry?.parentSessionID,
                depth: 0,
                subagentCount: 0,
                subagentAttentionCount: 0,
                overseenSessionCount: 0,
                isOverseen: false,
                isActiveTab: false,
                runState: runState,
                attentionState: nil,
                attentionMarkedAt: nil,
                activityDate: descriptor.dateInfo.activityDate ?? stashed.stashedAt,
                worktree: nil,
                worktreeLabel: entry?.worktreeBindingSummaries.first?.visualLabel
                    ?? entry?.worktreeBindingSummaries.first?.worktreeName
                    ?? entry?.worktreeBindingSummaries.first?.branch,
                mergeAttention: nil,
                mergeLabel: entry?.activeWorktreeMergeSummaries.max(by: { $0.updatedAt < $1.updatedAt })?.targetLabel,
                isMCPControlled: entry?.isMCPOriginated == true,
                isArchived: true,
                searchFieldSource: .empty,
                archivedSearchFields: descriptor.searchFields
            )
        }
    }

    static func allAgentsSorted(_ items: [AgentNavigationHUDItem], now: Date = Date()) -> [AgentNavigationHUDItem] {
        items
            .filter { isIncludedInAllAgentsHUD($0, now: now) }
            .sorted(by: allAgentsSort)
    }

    static func allAgentsSortedAndCapped(_ items: [AgentNavigationHUDItem], now: Date = Date()) -> [AgentNavigationHUDItem] {
        Array(allAgentsSorted(items, now: now).prefix(allAgentsCap))
    }

    private static func isIncludedInAllAgentsHUD(_ item: AgentNavigationHUDItem, now: Date) -> Bool {
        if item.runState?.isActive == true { return true }
        if item.attentionState != nil { return true }
        return item.latestActivityAt >= now.addingTimeInterval(-24 * 60 * 60)
    }

    private static func allAgentsSort(_ lhs: AgentNavigationHUDItem, _ rhs: AgentNavigationHUDItem) -> Bool {
        if (lhs.attentionState != nil) != (rhs.attentionState != nil) {
            return lhs.attentionState != nil
        }
        if (lhs.runState?.isActive == true) != (rhs.runState?.isActive == true) {
            return lhs.runState?.isActive == true
        }
        if lhs.latestActivityAt != rhs.latestActivityAt {
            return lhs.latestActivityAt > rhs.latestActivityAt
        }
        if lhs.workspaceTitle != rhs.workspaceTitle {
            return lhs.workspaceTitle.localizedCaseInsensitiveCompare(rhs.workspaceTitle) == .orderedAscending
        }
        if lhs.windowTitle != rhs.windowTitle {
            return lhs.windowTitle.localizedCaseInsensitiveCompare(rhs.windowTitle) == .orderedAscending
        }
        return lhs.id < rhs.id
    }

    @MainActor
    private static func currentWindowItems(windowState: WindowState) -> [AgentNavigationHUDItem] {
        guard let workspace = windowState.workspaceManager.activeWorkspace,
              !workspace.isSystemWorkspace
        else {
            return []
        }
        let agentModeVM = windowState.agentModeViewModel
        let tabs = windowState.promptManager.currentComposeTabs
        let currentTabID = windowState.promptManager.activeComposeTabID
        #if DEBUG
            let rowsStartMS = agentModeVM.perfRecorder.timestampMSIfEnabled()
        #endif
        let rows = agentModeVM.sidebarSessions(for: tabs)
        #if DEBUG
            agentModeVM.perfRecorder.durationEvent("hud.snapshot.sidebarRows", startMS: rowsStartMS, fields: ["rowCount": String(rows.count)])
            let rolesStartMS = agentModeVM.perfRecorder.timestampMSIfEnabled()
        #endif
        let roles = agentModeVM.agentSessionLinkOversightRoles(for: rows)
        #if DEBUG
            agentModeVM.perfRecorder.durationEvent("hud.snapshot.oversightRoles", startMS: rolesStartMS, fields: ["rowCount": String(rows.count)])
        #endif
        let attentionSnapshot = agentModeVM.ui.sessionSidebar.snapshot
        return currentWindowItems(
            rows: rows,
            currentTabID: currentTabID,
            windowID: windowState.windowID,
            workspaceID: workspace.id,
            workspaceTitle: workspace.name,
            windowTitle: windowState.displayedWindowTitle,
            runStateByTabID: agentModeVM.agentNavigationHUDRunStateByTabID(for: rows.map(\.tabID)),
            attentionRunStateByTabID: attentionSnapshot.attentionRunStateByTabID,
            attentionMarkedAtByTabID: attentionSnapshot.attentionMarkedAtByTabID,
            oversightRoleByTabID: roles,
            perfRecorder: agentModeVM.perfRecorder
        )
    }
}

@MainActor
extension AgentModeViewModel {
    func agentNavigationHUDRunStateByTabID(for tabIDs: [UUID]) -> [UUID: AgentSessionRunState] {
        Dictionary(uniqueKeysWithValues: tabIDs.compactMap { tabID in
            sessions[tabID].map { (tabID, $0.runState) }
        })
    }
}
