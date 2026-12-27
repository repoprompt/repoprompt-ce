import Foundation
import RepoPromptDomainRuntime

// Overseers tab layout. Only this tab nests by oversight; All, Pinned and Active keep the ordinary
// sidebar. Each overseer is a top-level row with the sessions it oversees one level beneath it.
// Nesting never goes deeper: an overseer that is itself overseen gets its own group and also
// appears as a plain child under its overseer, and a session with several overseers appears under
// each of them. Sessions whose overseers are not in this sidebar trail in "Overseen elsewhere".
//
// SEARCH-HELPER: overseers tab, overseer groups, overseen sessions, oversight nesting.

/// One directed oversight relationship between two sessions.
struct AgentSidebarOverseerRelation: Hashable {
    let overseerSessionID: UUID
    let overseenSessionID: UUID
}

/// Identity of one rendered occurrence of a session. A session normally renders once
/// (`.canonical`); the Overseers tab can render it under several overseers, so each occurrence
/// needs its own identity while selection and mutations stay per session.
enum AgentSidebarActiveOccurrenceID: Hashable {
    case canonical(UUID)
    case overseerRoot(UUID)
    case overseen(overseerTabID: UUID, tabID: UUID)
    case elsewhere(UUID)
}

struct AgentSidebarOverseerPresentation {
    /// Every rendered occurrence, duplicates included, with section headers on first rows.
    let renderedRows: [AgentSidebarRenderedActiveRow]
    /// Visible sessions in first-occurrence order: selection, shortcuts and navigation.
    let orderedUniqueSessions: [AgentModeViewModel.SidebarSession]
    /// Whether `currentTabID` forced a collapsed overseer group open or flipped a collapsed section's active dot.
    let currentTabIDAffectsCollapsedPresentation: Bool
    /// Tab IDs hidden in collapsed overseer groups or inside collapsed overseer sections.
    let collapsedSensitiveTabIDs: Set<UUID>
}

@MainActor
enum AgentSidebarOverseerSectionBuilder {
    static let overseersTitle = "Overseers"
    static let elsewhereTitle = "Overseen elsewhere"

    /// - Parameters:
    ///   - rows: canonical rows (one per session) in sidebar order.
    ///   - matchesSearch: nil when search is inactive; otherwise whether a row directly matches.
    static func build(
        rows: [AgentModeViewModel.SidebarSession],
        relations: Set<AgentSidebarOverseerRelation>,
        matchesSearch: ((AgentModeViewModel.SidebarSession) -> Bool)?,
        collapsedKeys: Set<AgentSidebarThreadKey>,
        collapsedSections: Set<AgentSidebarSectionID> = [],
        currentTabID: UUID?,
        attentionTabIDs: Set<UUID>,
        sortConfig: AgentSidebarSortConfiguration = .default,
        attentionStates: [UUID: AgentSessionRunState] = [:],
        liveStates: [UUID: AgentSessionRunState] = [:]
    ) -> AgentSidebarOverseerPresentation {
        var rowBySessionID: [UUID: AgentModeViewModel.SidebarSession] = [:]
        var position: [UUID: Int] = [:]
        for (index, row) in rows.enumerated() {
            guard let sessionID = row.sessionID, rowBySessionID[sessionID] == nil else { continue }
            rowBySessionID[sessionID] = row
            position[sessionID] = index
        }

        var overseen: [UUID: Set<UUID>] = [:]
        var overseers: [UUID: Set<UUID>] = [:]
        for relation in relations where relation.overseerSessionID != relation.overseenSessionID {
            overseen[relation.overseerSessionID, default: []].insert(relation.overseenSessionID)
            overseers[relation.overseenSessionID, default: []].insert(relation.overseerSessionID)
        }

        func rank(_ row: AgentModeViewModel.SidebarSession) -> Int {
            row.sessionID.flatMap { position[$0] } ?? .max
        }
        /// Sort within each relationship level. A child never moves its overseer,
        /// and a shared child keeps one occurrence under every relevant overseer.
        func precedes(_ lhs: AgentModeViewModel.SidebarSession, _ rhs: AgentModeViewModel.SidebarSession) -> Bool {
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            switch sortConfig.mode {
            case .name:
                let comparison = lhs.title.localizedStandardCompare(rhs.title)
                if comparison != .orderedSame {
                    return sortConfig.effectiveIsReversed ? comparison == .orderedDescending : comparison == .orderedAscending
                }
                return rank(lhs) < rank(rhs)
            case .attention:
                let left = AgentSidebarRowSorter.attentionTier(
                    live: liveStates[lhs.tabID] ?? lhs.searchFieldSource.runState, unseen: attentionStates[lhs.tabID]
                )
                let right = AgentSidebarRowSorter.attentionTier(
                    live: liveStates[rhs.tabID] ?? rhs.searchFieldSource.runState, unseen: attentionStates[rhs.tabID]
                )
                if left != right { return left < right }
            case .custom:
                if lhs.isPinned {
                    let left = lhs.searchFieldSource.pinnedOrder ?? .max
                    let right = rhs.searchFieldSource.pinnedOrder ?? .max
                    if left != right { return left < right }
                }
            case .recentActivity:
                break
            }
            let lhsDate = lhs.lastUserMessageAt ?? lhs.activityDate
            let rhsDate = rhs.lastUserMessageAt ?? rhs.activityDate
            if lhsDate != rhsDate {
                return sortConfig.effectiveIsReversed ? lhsDate < rhsDate : lhsDate > rhsDate
            }
            return rank(lhs) < rank(rhs)
        }

        // Roots: visible sessions overseeing anyone (even sessions outside this sidebar), pinned
        // first, otherwise in their own sidebar order so a busy child never moves its overseer.
        let rootRows = rows.filter { row in
            guard let sessionID = row.sessionID, rowBySessionID[sessionID]?.id == row.id else { return false }
            return overseen[sessionID]?.isEmpty == false
        }
        let orderedRoots = rootRows.sorted(by: precedes)
        let rootSessionIDs = Set(orderedRoots.compactMap(\.sessionID))

        let effectiveCollapsedSections = matchesSearch == nil ? collapsedSections : []
        var rendered: [AgentSidebarRenderedActiveRow] = []
        var currentTabIDAffectsCollapsedPresentation = false
        var collapsedSensitiveTabIDs = Set<UUID>()

        var overseerEntries: [(session: AgentModeViewModel.SidebarSession, id: AgentSidebarActiveOccurrenceID)] = []
        for root in orderedRoots {
            guard let rootSessionID = root.sessionID else { continue }
            let allChildren = (overseen[rootSessionID] ?? [])
                .compactMap { rowBySessionID[$0] }
                .filter { $0.sessionID != rootSessionID }
                .sorted(by: precedes)
            let children: [AgentModeViewModel.SidebarSession]
            if let matchesSearch {
                if matchesSearch(root) {
                    children = allChildren
                } else {
                    children = allChildren.filter(matchesSearch)
                    guard !children.isEmpty else { continue }
                }
            } else {
                children = allChildren
            }
            let key = AgentSidebarThreadKey.overseerGroup(root.tabID)
            let containsCurrent = currentTabID.map { current in children.contains { $0.tabID == current } } ?? false
            let wouldCollapse = !children.isEmpty && matchesSearch == nil && collapsedKeys.contains(key)
            if wouldCollapse, containsCurrent {
                currentTabIDAffectsCollapsedPresentation = true
            }
            let isCollapsed = wouldCollapse && !containsCurrent
            overseerEntries.append((
                root.withThreadPresentation(
                    depth: 0,
                    threadKey: key,
                    hasThreadChildren: !children.isEmpty,
                    isThreadCollapsed: isCollapsed,
                    hiddenThreadDescendantCount: isCollapsed ? children.count : 0,
                    hiddenThreadDescendantAttentionCount: isCollapsed ? children.count(where: { attentionTabIDs.contains($0.tabID) }) : 0,
                    threadActivityDate: root.lastUserMessageAt ?? root.activityDate
                ),
                .overseerRoot(root.tabID)
            ))
            guard !isCollapsed else {
                for child in children {
                    collapsedSensitiveTabIDs.insert(child.tabID)
                }
                continue
            }
            for child in children {
                overseerEntries.append((
                    child.withThreadPresentation(
                        depth: 1,
                        threadKey: nil,
                        hasThreadChildren: false,
                        isThreadCollapsed: false,
                        hiddenThreadDescendantCount: 0,
                        hiddenThreadDescendantAttentionCount: 0,
                        threadActivityDate: child.lastUserMessageAt ?? child.activityDate
                    ),
                    .overseen(overseerTabID: root.tabID, tabID: child.tabID)
                ))
            }
        }

        if !overseerEntries.isEmpty {
            let isSectionCollapsed = effectiveCollapsedSections.contains(.overseers)
            let containsActive = currentTabID.map { active in overseerEntries.contains { $0.session.tabID == active } } ?? false
            if isSectionCollapsed {
                if containsActive { currentTabIDAffectsCollapsedPresentation = true }
                for entry in overseerEntries {
                    collapsedSensitiveTabIDs.insert(entry.session.tabID)
                }
            }
            let attentionCount = overseerEntries.reduce(0) { count, entry in
                count + (attentionTabIDs.contains(entry.session.tabID) ? 1 : 0)
                    + entry.session.hiddenThreadDescendantAttentionCount
            }
            for (index, entry) in overseerEntries.enumerated() {
                if isSectionCollapsed, index > 0 { break }
                rendered.append(AgentSidebarRenderedActiveRow(
                    session: entry.session,
                    showsHeader: index == 0,
                    isFirstHeader: rendered.isEmpty,
                    headerTitle: overseersTitle,
                    sectionID: index == 0 ? .overseers : nil,
                    containingSection: .overseers,
                    isSectionCollapsed: isSectionCollapsed,
                    sectionRowCount: overseerEntries.count,
                    sectionContainsActive: containsActive,
                    sectionAttentionCount: attentionCount,
                    suppressesInlinePinIndicator: false,
                    hidesRow: isSectionCollapsed,
                    occurrenceID: entry.id
                ))
            }
        }

        // Overseen sessions with no overseer in this sidebar (other workspace, archived, closed).
        let elsewhere = rows.filter { row in
            guard let sessionID = row.sessionID, rowBySessionID[sessionID]?.id == row.id,
                  !rootSessionIDs.contains(sessionID),
                  let observerIDs = overseers[sessionID], !observerIDs.isEmpty,
                  !observerIDs.contains(where: { rowBySessionID[$0] != nil })
            else { return false }
            return matchesSearch?(row) ?? true
        }.sorted(by: precedes)

        if !elsewhere.isEmpty {
            let isSectionCollapsed = effectiveCollapsedSections.contains(.overseenElsewhere)
            let containsActive = currentTabID.map { active in elsewhere.contains { $0.tabID == active } } ?? false
            if isSectionCollapsed {
                if containsActive { currentTabIDAffectsCollapsedPresentation = true }
                for row in elsewhere {
                    collapsedSensitiveTabIDs.insert(row.tabID)
                }
            }
            let attentionCount = elsewhere.count(where: { attentionTabIDs.contains($0.tabID) })
            for (index, row) in elsewhere.enumerated() {
                if isSectionCollapsed, index > 0 { break }
                rendered.append(AgentSidebarRenderedActiveRow(
                    session: row.withThreadPresentation(
                        depth: 0,
                        threadKey: nil,
                        hasThreadChildren: false,
                        isThreadCollapsed: false,
                        hiddenThreadDescendantCount: 0,
                        hiddenThreadDescendantAttentionCount: 0,
                        threadActivityDate: row.lastUserMessageAt ?? row.activityDate
                    ),
                    showsHeader: index == 0,
                    isFirstHeader: rendered.isEmpty,
                    headerTitle: elsewhereTitle,
                    sectionID: index == 0 ? .overseenElsewhere : nil,
                    containingSection: .overseenElsewhere,
                    isSectionCollapsed: isSectionCollapsed,
                    sectionRowCount: elsewhere.count,
                    sectionContainsActive: containsActive,
                    sectionAttentionCount: attentionCount,
                    suppressesInlinePinIndicator: false,
                    hidesRow: isSectionCollapsed,
                    occurrenceID: .elsewhere(row.tabID)
                ))
            }
        }

        var seen = Set<UUID>()
        let unique = rendered.filter { !$0.hidesRow }.map(\.session).filter { seen.insert($0.tabID).inserted }
        return AgentSidebarOverseerPresentation(
            renderedRows: rendered,
            orderedUniqueSessions: unique,
            currentTabIDAffectsCollapsedPresentation: currentTabIDAffectsCollapsedPresentation,
            collapsedSensitiveTabIDs: collapsedSensitiveTabIDs
        )
    }
}
