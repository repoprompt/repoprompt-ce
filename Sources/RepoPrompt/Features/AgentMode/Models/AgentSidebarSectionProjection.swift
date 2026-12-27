import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

// Pure sidebar sorting, sectioning, and date-bucket projection models.
// Kept in `Features/AgentMode/Models` so ViewModels never depend on SwiftUI Views.
//
// SEARCH-HELPER: sidebar sections, sidebar groups, sidebar sort, date buckets.

/// Summary facts for one sidebar section, computed over the full unpaged section so collapsed or
/// partially-paged headers always display accurate counts and urgent indicators.
struct AgentSidebarSectionSummary: Equatable {
    var rowCount: Int = 0
    var containsActive: Bool = false
    var attentionCount: Int = 0
}

struct AgentSidebarActiveDateGroup: Identifiable {
    let id: UUID
    let bucket: AgentSidebarDateSectionBucket
    let rows: [AgentModeViewModel.SidebarSession]
}

struct AgentSidebarActiveDateSection: Identifiable {
    let id: UUID
    let bucket: AgentSidebarDateSectionBucket
    var groups: [AgentSidebarActiveDateGroup]
}

struct AgentSidebarArchivedDateRow: Identifiable {
    let stashed: StashedTab
    let dateInfo: AgentModeViewModel.SidebarSessionDateInfo

    var id: UUID {
        stashed.id
    }
}

/// One visible archived row.
///
/// `id` is `StashedTab.id`, assigned once when the tab is stashed and kept on
/// the persisted stash record. A new id destroys the SwiftUI row and cancels
/// an in-flight tap.
struct AgentSidebarRenderedArchivedRow: Identifiable {
    let row: AgentSidebarArchivedDateRow
    let showsHeader: Bool
    let isFirstHeader: Bool
    let headerTitle: String

    var id: UUID {
        row.id
    }
}

struct AgentSidebarArchivedDateSection: Identifiable {
    let id: UUID
    let bucket: AgentSidebarDateSectionBucket
    var rows: [AgentSidebarArchivedDateRow]
}

/// Pure, presentation-only sorter for already-threaded sidebar rows.
/// Switching sort modes never mutates persisted `pinnedOrder` or `sidebarGroupItemOrder` fields.
enum AgentSidebarRowSorter {
    private struct ThreadCluster {
        let rows: [AgentModeViewModel.SidebarSession]
        let originalIndex: Int

        var root: AgentModeViewModel.SidebarSession {
            rows[0]
        }

        let activityDate: Date

        init(rows: [AgentModeViewModel.SidebarSession], originalIndex: Int) {
            self.rows = rows
            self.originalIndex = originalIndex
            activityDate = rows.reduce(Date.distantPast) { latest, row in
                max(latest, row.threadActivityDate ?? row.lastUserMessageAt ?? row.activityDate)
            }
        }

        var pinnedOrder: Int? {
            root.searchFieldSource.pinnedOrder
        }

        var sidebarGroup: String? {
            root.searchFieldSource.sidebarGroup
        }

        var sidebarGroupOrder: Int? {
            root.searchFieldSource.sidebarGroupOrder
        }

        var sidebarGroupItemOrder: Int? {
            root.searchFieldSource.sidebarGroupItemOrder
        }

        var isUngroupedPinned: Bool {
            root.isPinned && sidebarGroup == nil
        }
    }

    static func sort(
        _ rows: [AgentModeViewModel.SidebarSession],
        config: AgentSidebarSortConfiguration,
        attentionRunStateByTabID: [UUID: AgentSessionRunState] = [:],
        liveRunStateByTabID: [UUID: AgentSessionRunState] = [:]
    ) -> [AgentModeViewModel.SidebarSession] {
        guard !rows.isEmpty else { return [] }
        let threads = extractThreads(from: rows)
        guard !threads.isEmpty else { return rows }

        var pinnedThreads: [ThreadCluster] = []
        var groupedThreads: [String: [ThreadCluster]] = [:]
        var groupOrderEntries: [(group: String, order: Int?)] = []
        var ordinaryThreads: [ThreadCluster] = []

        for thread in threads {
            if let group = thread.sidebarGroup {
                groupedThreads[group, default: []].append(thread)
                groupOrderEntries.append((group, thread.sidebarGroupOrder))
            } else if thread.isUngroupedPinned {
                pinnedThreads.append(thread)
            } else {
                ordinaryThreads.append(thread)
            }
        }

        let attentionTierCache: [Int: Int] = if config.mode == .attention {
            Dictionary(uniqueKeysWithValues: threads.map { thread in
                (thread.originalIndex, attentionTier(
                    for: thread,
                    attentionRunStateByTabID: attentionRunStateByTabID,
                    liveRunStateByTabID: liveRunStateByTabID
                ))
            })
        } else {
            [:]
        }

        func compareRecency(_ lhs: ThreadCluster, _ rhs: ThreadCluster, reversed: Bool) -> Bool {
            let lhsDate = lhs.activityDate
            let rhsDate = rhs.activityDate
            if lhsDate != rhsDate {
                return reversed ? lhsDate < rhsDate : lhsDate > rhsDate
            }
            return lhs.originalIndex < rhs.originalIndex
        }

        func compareName(_ lhs: ThreadCluster, _ rhs: ThreadCluster, reversed: Bool) -> Bool {
            let cmp = lhs.root.title.localizedStandardCompare(rhs.root.title)
            if cmp != .orderedSame {
                return reversed ? cmp == .orderedDescending : cmp == .orderedAscending
            }
            return lhs.root.tabID.uuidString < rhs.root.tabID.uuidString
        }

        func compareAttention(_ lhs: ThreadCluster, _ rhs: ThreadCluster) -> Bool {
            let lhsTier = attentionTierCache[lhs.originalIndex] ?? 3
            let rhsTier = attentionTierCache[rhs.originalIndex] ?? 3
            if lhsTier != rhsTier {
                return lhsTier < rhsTier
            }
            return compareRecency(lhs, rhs, reversed: false)
        }

        func compareCustomPinned(_ lhs: ThreadCluster, _ rhs: ThreadCluster) -> Bool {
            switch (lhs.pinnedOrder, rhs.pinnedOrder) {
            case let (.some(a), .some(b)) where a != b:
                a < b
            case (.some, .none):
                true
            case (.none, .some):
                false
            default:
                compareRecency(lhs, rhs, reversed: false)
            }
        }

        func compareCustomGroupItem(_ lhs: ThreadCluster, _ rhs: ThreadCluster) -> Bool {
            switch (lhs.sidebarGroupItemOrder, rhs.sidebarGroupItemOrder) {
            case let (.some(a), .some(b)) where a != b:
                return a < b
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            default:
                // A group may predate per-item order. In Custom Order retain its pinned
                // block and pin ranks until an explicit group order takes precedence.
                if lhs.root.isPinned != rhs.root.isPinned {
                    return lhs.root.isPinned
                }
                if lhs.root.isPinned {
                    return compareCustomPinned(lhs, rhs)
                }
                return compareRecency(lhs, rhs, reversed: false)
            }
        }

        let reversed = config.effectiveIsReversed
        let sortedPinned: [ThreadCluster] = switch config.mode {
        case .recentActivity:
            pinnedThreads.sorted { compareRecency($0, $1, reversed: reversed) }
        case .custom:
            pinnedThreads.sorted(by: compareCustomPinned)
        case .name:
            pinnedThreads.sorted { compareName($0, $1, reversed: reversed) }
        case .attention:
            pinnedThreads.sorted(by: compareAttention)
        }

        let orderedGroupNames: [String] = switch config.mode {
        case .name:
            Array(Set(groupedThreads.keys)).sorted { lhs, rhs in
                let cmp = lhs.localizedStandardCompare(rhs)
                return reversed ? cmp == .orderedDescending : cmp == .orderedAscending
            }
        case .recentActivity, .custom, .attention:
            DomainAgentSessionSidebarGroup.orderedGroups(groupOrderEntries)
        }

        var result: [AgentModeViewModel.SidebarSession] = []
        result.reserveCapacity(rows.count)

        for thread in sortedPinned {
            result.append(contentsOf: thread.rows)
        }

        for groupName in orderedGroupNames {
            let items = groupedThreads[groupName] ?? []
            let sortedItems: [ThreadCluster] = switch config.mode {
            case .recentActivity:
                items.sorted { compareRecency($0, $1, reversed: reversed) }
            case .custom:
                items.sorted(by: compareCustomGroupItem)
            case .name:
                items.sorted { compareName($0, $1, reversed: reversed) }
            case .attention:
                items.sorted(by: compareAttention)
            }
            for thread in sortedItems {
                result.append(contentsOf: thread.rows)
            }
        }

        let sortedOrdinary: [ThreadCluster] = switch config.mode {
        case .recentActivity:
            ordinaryThreads.sorted { compareRecency($0, $1, reversed: reversed) }
        case .custom:
            ordinaryThreads.sorted { compareRecency($0, $1, reversed: false) }
        case .name:
            ordinaryThreads.sorted { compareName($0, $1, reversed: reversed) }
        case .attention:
            ordinaryThreads.sorted(by: compareAttention)
        }

        for thread in sortedOrdinary {
            result.append(contentsOf: thread.rows)
        }

        return result
    }

    private static func extractThreads(
        from rows: [AgentModeViewModel.SidebarSession]
    ) -> [ThreadCluster] {
        var clusters: [ThreadCluster] = []
        var current: [AgentModeViewModel.SidebarSession] = []
        for row in rows {
            if row.depth == 0, !current.isEmpty {
                clusters.append(ThreadCluster(rows: current, originalIndex: clusters.count))
                current.removeAll(keepingCapacity: true)
            }
            current.append(row)
        }
        if !current.isEmpty {
            clusters.append(ThreadCluster(rows: current, originalIndex: clusters.count))
        }
        return clusters
    }

    private static func attentionTier(
        for thread: ThreadCluster,
        attentionRunStateByTabID: [UUID: AgentSessionRunState],
        liveRunStateByTabID: [UUID: AgentSessionRunState]
    ) -> Int {
        var bestTier = 3
        for row in thread.rows {
            let tier = attentionTier(
                live: liveRunStateByTabID[row.tabID] ?? row.searchFieldSource.runState,
                unseen: attentionRunStateByTabID[row.tabID]
            )
            if tier == 0 { return 0 }
            bestTier = min(bestTier, tier)
            if row.hiddenThreadDescendantAttentionCount > 0 {
                bestTier = min(bestTier, 2)
            }
        }
        return bestTier
    }

    static func attentionTier(live: AgentSessionRunState?, unseen: AgentSessionRunState?) -> Int {
        if let live, isNeedsUserNow(live) { return 0 }
        if let unseen, isNeedsUserNow(unseen) { return 0 }
        if live == .running { return 1 }
        return unseen == .completed ? 2 : 3
    }

    private static func isNeedsUserNow(_ state: AgentSessionRunState) -> Bool {
        switch state {
        case .failed, .waitingForUser, .waitingForQuestion, .waitingForApproval:
            true
        case .idle, .running, .completed, .cancelled:
            false
        }
    }
}

enum AgentSidebarDateSectionBuilder {
    struct SectionRenderPlan {
        let renderedRows: [AgentSidebarRenderedActiveRow]
        let summaries: [AgentSidebarSectionID: AgentSidebarSectionSummary]
        let sectionOrder: [AgentSidebarSectionID]
        let rootTabIDsBySection: [AgentSidebarSectionID: [UUID]]
        /// True when any collapsed section currently displays the active indicator for `currentTabID`.
        let collapsedSectionContainsActive: Bool
        /// Tab IDs inside collapsed sections (whose selection would flip a collapsed header's active dot).
        let collapsedSectionTabIDs: Set<UUID>
    }

    static func activeSections(
        for rows: [AgentModeViewModel.SidebarSession],
        now: Date = Date(),
        calendar: Calendar = .current,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) -> [AgentSidebarActiveDateSection] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let groups = activeGroups(for: rows, now: now, calendar: calendar)
        return activeSections(
            forGroups: groups,
            rowCount: rows.count,
            startMS: {
                #if DEBUG
                    return startMS
                #else
                    return nil
                #endif
            }(),
            perfRecorder: perfRecorder
        )
    }

    static func activeSections(
        forGroups groups: [AgentSidebarActiveDateGroup],
        rowCount: Int,
        startMS: Double? = nil,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) -> [AgentSidebarActiveDateSection] {
        #if DEBUG
            let effectiveStartMS = startMS ?? perfRecorder.timestampMSIfEnabled()
        #endif
        var sections: [AgentSidebarActiveDateSection] = []
        var ordinals: [AgentSidebarDateSectionBucket: Int] = [:]
        for group in groups {
            if !sections.isEmpty, sections[sections.count - 1].bucket == group.bucket {
                sections[sections.count - 1].groups.append(group)
            } else {
                let ordinal = ordinals[group.bucket, default: 0]
                ordinals[group.bucket] = ordinal + 1
                sections.append(AgentSidebarActiveDateSection(
                    id: group.bucket.sectionID(ordinal: ordinal),
                    bucket: group.bucket,
                    groups: [group]
                ))
            }
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.dateSections.active",
                startMS: effectiveStartMS,
                fields: [
                    "groupCount": String(groups.count),
                    "rowCount": String(rowCount),
                    "sectionCount": String(sections.count)
                ]
            )
        #endif
        return sections
    }

    static func activeGroups(
        for rows: [AgentModeViewModel.SidebarSession],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [AgentSidebarActiveDateGroup] {
        let dayBoundaries = AgentSidebarDateSectionBucket.DayBoundaries(now: now, calendar: calendar)
        var groups: [AgentSidebarActiveDateGroup] = []
        groups.reserveCapacity(rows.count)
        var currentRows: [AgentModeViewModel.SidebarSession] = []

        func bucket(for firstRow: AgentModeViewModel.SidebarSession) -> AgentSidebarDateSectionBucket {
            if firstRow.isPinned { return .pinned }
            var capturedBucket: AgentSidebarDateSectionBucket?
            var freshestDate = firstRow.threadActivityDate ?? firstRow.lastUserMessageAt ?? firstRow.activityDate
            for row in currentRows {
                if let candidate = row.restorationDateBucket {
                    if let existing = capturedBucket {
                        if candidate.sortOrder < existing.sortOrder {
                            capturedBucket = candidate
                        }
                    } else {
                        capturedBucket = candidate
                    }
                }
                let rowDate = row.threadActivityDate ?? row.lastUserMessageAt ?? row.activityDate
                if rowDate > freshestDate {
                    freshestDate = rowDate
                }
            }
            return capturedBucket ?? dayBoundaries.bucket(for: freshestDate)
        }

        func flushCurrentRows() {
            guard let firstRow = currentRows.first else { return }
            groups.append(AgentSidebarActiveDateGroup(
                id: firstRow.id,
                bucket: bucket(for: firstRow),
                rows: currentRows
            ))
            currentRows.removeAll(keepingCapacity: true)
        }

        for row in rows {
            if row.depth == 0 {
                flushCurrentRows()
            }
            currentRows.append(row)
        }
        flushCurrentRows()
        return groups
    }

    static func archivedSections(
        for tabs: [StashedTab],
        now: Date = Date(),
        calendar: Calendar = .current,
        dateInfo: (StashedTab) -> AgentModeViewModel.SidebarSessionDateInfo,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) -> [AgentSidebarArchivedDateSection] {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let dayBoundaries = AgentSidebarDateSectionBucket.DayBoundaries(now: now, calendar: calendar)
        var sections: [AgentSidebarArchivedDateSection] = []
        var ordinals: [AgentSidebarDateSectionBucket: Int] = [:]
        for stashed in tabs {
            let info = dateInfo(stashed)
            let bucketDate = info.lastEngagementAt ?? info.activityDate ?? stashed.stashedAt
            let bucket = dayBoundaries.bucket(for: bucketDate)
            let row = AgentSidebarArchivedDateRow(stashed: stashed, dateInfo: info)
            if !sections.isEmpty, sections[sections.count - 1].bucket == bucket {
                sections[sections.count - 1].rows.append(row)
            } else {
                let ordinal = ordinals[bucket, default: 0]
                ordinals[bucket] = ordinal + 1
                sections.append(AgentSidebarArchivedDateSection(
                    id: bucket.sectionID(ordinal: ordinal),
                    bucket: bucket,
                    rows: [row]
                ))
            }
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.dateSections.archived",
                startMS: startMS,
                fields: [
                    "rowCount": String(sections.reduce(0) { $0 + $1.rows.count }),
                    "sectionCount": String(sections.count),
                    "tabCount": String(tabs.count)
                ]
            )
        #endif
        return sections
    }

    static func renderedActiveRows(
        for sections: [AgentSidebarActiveDateSection]
    ) -> [AgentSidebarRenderedActiveRow] {
        var rendered: [AgentSidebarRenderedActiveRow] = []
        rendered.reserveCapacity(sections.reduce(0) { total, section in
            total + section.groups.reduce(0) { $0 + $1.rows.count }
        })
        appendActiveRows(for: sections, to: &rendered)
        return rendered
    }

    static func appendActiveRows(
        for sections: [AgentSidebarActiveDateSection],
        to rendered: inout [AgentSidebarRenderedActiveRow]
    ) {
        for section in sections {
            var isFirstRowOfSection = true
            for group in section.groups {
                for session in group.rows {
                    let showsHeader = isFirstRowOfSection
                    rendered.append(AgentSidebarRenderedActiveRow(
                        session: session,
                        showsHeader: showsHeader,
                        isFirstHeader: rendered.isEmpty,
                        headerTitle: section.bucket.title
                    ))
                    isFirstRowOfSection = false
                }
            }
        }
    }

    static func renderedArchivedRows(
        for sections: [AgentSidebarArchivedDateSection]
    ) -> [AgentSidebarRenderedArchivedRow] {
        var rendered: [AgentSidebarRenderedArchivedRow] = []
        rendered.reserveCapacity(sections.reduce(0) { $0 + $1.rows.count })
        var hasShownHeader = false
        for section in sections {
            for (index, row) in section.rows.enumerated() {
                let showsHeader = index == 0
                rendered.append(AgentSidebarRenderedArchivedRow(
                    row: row,
                    showsHeader: showsHeader,
                    isFirstHeader: showsHeader && !hasShownHeader,
                    headerTitle: section.bucket.title
                ))
                if showsHeader {
                    hasShownHeader = true
                }
            }
        }
        return rendered
    }

    /// Single-pass section projection returning rendered rows, summaries, section order,
    /// reorderable root-tab lookup, and collapsed-section sensitivity for `currentTabID` caching.
    static func renderedSectionPlan(
        for rows: [AgentModeViewModel.SidebarSession],
        sortConfig: AgentSidebarSortConfiguration = .default,
        collapsedSections: Set<AgentSidebarSectionID> = [],
        sectionSummaries: [AgentSidebarSectionID: AgentSidebarSectionSummary]? = nil,
        searchText: String = "",
        currentTabID: UUID? = nil,
        attentionTabIDs: Set<UUID> = [],
        isRestoringBaseline: Bool = false,
        now: Date = Date(),
        calendar: Calendar = .current,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) -> SectionRenderPlan {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let effectiveCollapsed = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? collapsedSections
            : []
        let sections = buildStructuredSections(
            for: rows,
            sortConfig: sortConfig,
            isRestoringBaseline: isRestoringBaseline,
            now: now,
            calendar: calendar
        )
        var rendered: [AgentSidebarRenderedActiveRow] = []
        rendered.reserveCapacity(rows.count)
        var summaries: [AgentSidebarSectionID: AgentSidebarSectionSummary] = [:]
        summaries.reserveCapacity(sections.count)
        var sectionOrder: [AgentSidebarSectionID] = []
        sectionOrder.reserveCapacity(sections.count)
        var rootTabIDsBySection: [AgentSidebarSectionID: [UUID]] = [:]
        var collapsedSectionContainsActive = false
        var collapsedSectionTabIDs = Set<UUID>()

        for section in sections {
            sectionOrder.append(section.id)
            let isCollapsed = effectiveCollapsed.contains(section.id)
            let summary: AgentSidebarSectionSummary
            if let provided = sectionSummaries?[section.id] {
                summary = provided
            } else {
                var containsActive = false
                var attentionCount = 0
                for row in section.rows {
                    if currentTabID == row.tabID {
                        containsActive = true
                    }
                    attentionCount += (attentionTabIDs.contains(row.tabID) ? 1 : 0)
                        + row.hiddenThreadDescendantAttentionCount
                }
                summary = AgentSidebarSectionSummary(
                    rowCount: section.rows.count,
                    containsActive: containsActive,
                    attentionCount: attentionCount
                )
            }
            summaries[section.id] = summary

            if section.id == .pinned || section.id.groupName != nil {
                var roots: [UUID] = []
                for row in section.rows where row.depth == 0 {
                    roots.append(row.tabID)
                }
                rootTabIDsBySection[section.id, default: []].append(contentsOf: roots)
            }

            if isCollapsed {
                if summary.containsActive {
                    collapsedSectionContainsActive = true
                }
                for row in section.rows {
                    collapsedSectionTabIDs.insert(row.tabID)
                }
            }

            let suppressesPin = section.id == .pinned
            for (rowIndex, session) in section.rows.enumerated() {
                if isCollapsed, rowIndex > 0 { break }
                rendered.append(AgentSidebarRenderedActiveRow(
                    session: session,
                    showsHeader: rowIndex == 0,
                    isFirstHeader: rendered.isEmpty,
                    headerTitle: section.title,
                    sectionID: rowIndex == 0 ? section.id : nil,
                    containingSection: section.id,
                    isSectionCollapsed: isCollapsed,
                    sectionRowCount: summary.rowCount,
                    sectionContainsActive: summary.containsActive,
                    sectionAttentionCount: summary.attentionCount,
                    suppressesInlinePinIndicator: suppressesPin,
                    hidesRow: isCollapsed
                ))
            }
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.sections.rendered",
                startMS: startMS,
                fields: [
                    "rowCount": String(rows.count),
                    "sectionCount": String(sections.count),
                    "renderedCount": String(rendered.count)
                ]
            )
        #endif
        return SectionRenderPlan(
            renderedRows: rendered,
            summaries: summaries,
            sectionOrder: sectionOrder,
            rootTabIDsBySection: rootTabIDsBySection,
            collapsedSectionContainsActive: collapsedSectionContainsActive,
            collapsedSectionTabIDs: collapsedSectionTabIDs
        )
    }

    /// Unified collapsible section builder for all active sidebar sections:
    /// Pinned, custom groups, date buckets (`Today` / `Yesterday` / `Previous`), and flat `Sessions`.
    static func renderedActiveRowsWithSections(
        for rows: [AgentModeViewModel.SidebarSession],
        sortConfig: AgentSidebarSortConfiguration = .default,
        collapsedSections: Set<AgentSidebarSectionID> = [],
        sectionSummaries: [AgentSidebarSectionID: AgentSidebarSectionSummary]? = nil,
        searchText: String = "",
        currentTabID: UUID? = nil,
        attentionTabIDs: Set<UUID> = [],
        isRestoringBaseline: Bool = false,
        now: Date = Date(),
        calendar: Calendar = .current,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) -> [AgentSidebarRenderedActiveRow] {
        renderedSectionPlan(
            for: rows,
            sortConfig: sortConfig,
            collapsedSections: collapsedSections,
            sectionSummaries: sectionSummaries,
            searchText: searchText,
            currentTabID: currentTabID,
            attentionTabIDs: attentionTabIDs,
            isRestoringBaseline: isRestoringBaseline,
            now: now,
            calendar: calendar,
            perfRecorder: perfRecorder
        ).renderedRows
    }

    /// Compatibility wrapper for callers/tests passing raw custom group names.
    static func renderedActiveRowsWithGroups(
        for rows: [AgentModeViewModel.SidebarSession],
        collapsedGroups: Set<String>,
        searchText: String = "",
        now: Date = Date(),
        calendar: Calendar = .current,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) -> [AgentSidebarRenderedActiveRow] {
        renderedActiveRowsWithSections(
            for: rows,
            sortConfig: .default,
            collapsedSections: Set(collapsedGroups.map(AgentSidebarSectionID.group)),
            searchText: searchText,
            now: now,
            calendar: calendar,
            perfRecorder: perfRecorder
        )
    }

    private struct StructuredSection {
        let id: AgentSidebarSectionID
        let title: String
        let rows: [AgentModeViewModel.SidebarSession]
    }

    private static func buildStructuredSections(
        for rows: [AgentModeViewModel.SidebarSession],
        sortConfig: AgentSidebarSortConfiguration,
        isRestoringBaseline: Bool,
        now: Date,
        calendar: Calendar
    ) -> [StructuredSection] {
        guard !rows.isEmpty else { return [] }

        var rowsByGroup: [String: [AgentModeViewModel.SidebarSession]] = [:]
        var groupOrderEntries: [(group: String, order: Int?)] = []
        var ungroupedPinned: [AgentModeViewModel.SidebarSession] = []
        var ungroupedOrdinaryGroups: [AgentSidebarActiveDateGroup] = []
        var ungroupedOrdinaryRowCount = 0

        for thread in activeGroups(for: rows, now: now, calendar: calendar) {
            if let name = thread.rows.first?.searchFieldSource.sidebarGroup {
                rowsByGroup[name, default: []].append(contentsOf: thread.rows)
                groupOrderEntries.append((name, thread.rows.first?.searchFieldSource.sidebarGroupOrder))
            } else if thread.bucket == .pinned {
                ungroupedPinned.append(contentsOf: thread.rows)
            } else {
                ungroupedOrdinaryGroups.append(thread)
                ungroupedOrdinaryRowCount += thread.rows.count
            }
        }

        var result: [StructuredSection] = []

        if !ungroupedPinned.isEmpty {
            result.append(StructuredSection(
                id: .pinned,
                title: AgentSidebarDateSectionBucket.pinned.title,
                rows: ungroupedPinned
            ))
        }

        let orderedGroups: [String] = if !isRestoringBaseline, sortConfig.mode == .name {
            Array(rowsByGroup.keys).sorted { lhs, rhs in
                let cmp = lhs.localizedStandardCompare(rhs)
                return sortConfig.effectiveIsReversed ? cmp == .orderedDescending : cmp == .orderedAscending
            }
        } else {
            DomainAgentSessionSidebarGroup.orderedGroups(groupOrderEntries)
        }

        for name in orderedGroups {
            guard let groupRows = rowsByGroup[name], !groupRows.isEmpty else { continue }
            result.append(StructuredSection(
                id: .group(name),
                title: name,
                rows: groupRows
            ))
        }

        if !ungroupedOrdinaryGroups.isEmpty {
            if isRestoringBaseline || sortConfig.mode.usesDateBuckets {
                let dateSections = activeSections(
                    forGroups: ungroupedOrdinaryGroups,
                    rowCount: ungroupedOrdinaryRowCount
                )
                for section in dateSections {
                    var sectionRows: [AgentModeViewModel.SidebarSession] = []
                    sectionRows.reserveCapacity(section.groups.reduce(0) { $0 + $1.rows.count })
                    for group in section.groups {
                        sectionRows.append(contentsOf: group.rows)
                    }
                    guard !sectionRows.isEmpty else { continue }
                    result.append(StructuredSection(
                        id: section.bucket == .pinned ? .pinned : .dateBucket(section.bucket),
                        title: section.bucket.title,
                        rows: sectionRows
                    ))
                }
            } else {
                var flatOrdinary: [AgentModeViewModel.SidebarSession] = []
                flatOrdinary.reserveCapacity(ungroupedOrdinaryRowCount)
                for group in ungroupedOrdinaryGroups {
                    flatOrdinary.append(contentsOf: group.rows)
                }
                result.append(StructuredSection(
                    id: .allSessions,
                    title: "Sessions",
                    rows: flatOrdinary
                ))
            }
        }

        return result
    }
}

/// Pure sidebar projection helpers factored out of `AgentModeViewModel` to keep the VM type family lean.
enum AgentSidebarProjectionSupport {
    struct ThreadCollapseResult {
        let sessions: [AgentModeViewModel.SidebarSession]
        let currentTabIDForcedOpenCollapsedBranch: Bool
        let collapsedHiddenTabIDs: Set<UUID>
    }

    static func sortArchivedTabs(
        _ filteredTabs: [StashedTab],
        sortConfig: AgentSidebarSortConfiguration,
        dateInfoByID: [UUID: AgentModeViewModel.SidebarSessionDateInfo]
    ) -> [StashedTab] {
        filteredTabs.sorted { lhs, rhs in
            switch sortConfig.mode {
            case .name:
                let cmp = lhs.tab.name.localizedStandardCompare(rhs.tab.name)
                if cmp != .orderedSame {
                    return sortConfig.effectiveIsReversed
                        ? cmp == .orderedDescending
                        : cmp == .orderedAscending
                }
                return lhs.id.uuidString < rhs.id.uuidString
            case .recentActivity, .custom, .attention:
                if lhs.tab.isPinned != rhs.tab.isPinned {
                    return lhs.tab.isPinned && !rhs.tab.isPinned
                }
                let lhsActivityDate = dateInfoByID[lhs.id]?.activityDate ?? .distantPast
                let rhsActivityDate = dateInfoByID[rhs.id]?.activityDate ?? .distantPast
                if lhsActivityDate != rhsActivityDate {
                    let reversed = sortConfig.mode == .recentActivity && sortConfig.effectiveIsReversed
                    return reversed ? lhsActivityDate < rhsActivityDate : lhsActivityDate > rhsActivityDate
                }
                if lhs.stashedAt != rhs.stashedAt {
                    let reversed = sortConfig.mode == .recentActivity && sortConfig.effectiveIsReversed
                    return reversed ? lhs.stashedAt < rhs.stashedAt : lhs.stashedAt > rhs.stashedAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
    }

    static func workspaceOrganizationMetadata(
        for composeTabs: [ComposeTabState]
    ) -> (groupNames: [String], hasManualOrder: Bool) {
        let groupEntries: [(group: String, order: Int?)] = composeTabs.compactMap { tab in
            tab.sidebarGroup.map { ($0, tab.sidebarGroupOrder) }
        }
        let availableGroupNames = DomainAgentSessionSidebarGroup.orderedGroups(groupEntries)
        let hasManualOrder = composeTabs.contains {
            ($0.isPinned && $0.pinnedOrder != nil) || ($0.sidebarGroup != nil && ($0.sidebarGroupOrder != nil || $0.sidebarGroupItemOrder != nil))
        }
        return (availableGroupNames, hasManualOrder)
    }

    static func filterRowsByTab(
        _ rows: [AgentModeViewModel.SidebarSession],
        in tab: AgentSidebarTab,
        needsUserTabIDs: Set<UUID>,
        overseerSessionIDs: Set<UUID>,
        liveRunStateByTabID: [UUID: AgentSessionRunState] = [:]
    ) -> [AgentModeViewModel.SidebarSession] {
        func matches(_ row: AgentModeViewModel.SidebarSession) -> Bool {
            switch tab {
            case .all: true
            case .pinned: row.isPinned
            case .active:
                (liveRunStateByTabID[row.tabID] ?? row.searchFieldSource.runState)?.isActive == true
                    || needsUserTabIDs.contains(row.tabID)
            case .overseers: row.sessionID.map(overseerSessionIDs.contains) ?? false
            }
        }
        guard tab != .all else { return rows }
        let sessionByID = Dictionary(
            rows.compactMap { row in row.sessionID.map { ($0, row) } },
            uniquingKeysWith: { _, new in new }
        )
        var kept = Set<UUID>()
        for row in rows where matches(row) {
            kept.insert(row.id)
            var cursor = row.parentSessionID
            var visited: Set<UUID> = []
            while let parentID = cursor, visited.insert(parentID).inserted, let parent = sessionByID[parentID] {
                kept.insert(parent.id)
                cursor = parent.parentSessionID
            }
        }
        return rows.filter { kept.contains($0.id) }
    }

    static func adjacentParentTabID(
        from activeTabID: UUID?,
        forward: Bool,
        rows: [AgentModeViewModel.SidebarSession]
    ) -> UUID? {
        let rootIndices = rows.indices.filter { rows[$0].depth == 0 }
        guard !rootIndices.isEmpty else { return nil }
        guard rootIndices.count > 1 else {
            let rootIndex = rootIndices[0]
            let rootTabID = rows[rootIndex].tabID
            guard let activeTabID,
                  let activeIndex = rows.firstIndex(where: { $0.tabID == activeTabID })
            else {
                return rootTabID
            }
            return activeIndex == rootIndex ? nil : rootTabID
        }
        guard let activeTabID,
              let activeIndex = rootIndices.first(where: { rows[$0].tabID == activeTabID })
              ?? rows.firstIndex(where: { $0.tabID == activeTabID })
        else {
            return rows[forward ? rootIndices[0] : rootIndices[rootIndices.count - 1]].tabID
        }

        let currentRootOrdinal = rootIndices.lastIndex(where: { $0 <= activeIndex }) ?? 0
        let offset = forward ? 1 : -1
        let nextRootOrdinal = (currentRootOrdinal + offset + rootIndices.count) % rootIndices.count
        return rows[rootIndices[nextRootOrdinal]].tabID
    }

    static func applyThreadCollapseWithMetadata(
        _ rows: [AgentModeViewModel.SidebarSession],
        sidebarTab: AgentSidebarTab,
        collapsedThreadKeys: Set<AgentSidebarThreadKey>,
        attentionByTabID: [UUID: AgentSessionRunState],
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource: String,
        perfRecorder: any AgentModePerfRecording
    ) -> ThreadCollapseResult {
        #if DEBUG
            let startMS = perfRecorder.timestampMSIfEnabled()
        #endif
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let source = diagnosticSource.isEmpty ? "unknown" : diagnosticSource
        guard !rows.isEmpty else {
            #if DEBUG
                perfRecorder.durationEvent(
                    "sidebar.threadCollapse",
                    startMS: startMS,
                    fields: [
                        "collapsedThreadKeyCount": String(collapsedThreadKeys.count),
                        "displayedRowCount": "0",
                        "hasCurrentTab": String(currentTabID != nil),
                        "hiddenDescendantTotal": "0",
                        "inputRowCount": "0",
                        "searchActive": String(isSearching),
                        "source": source
                    ]
                )
            #endif
            return ThreadCollapseResult(
                sessions: [],
                currentTabIDForcedOpenCollapsedBranch: false,
                collapsedHiddenTabIDs: []
            )
        }

        func threadKey(for row: AgentModeViewModel.SidebarSession) -> AgentSidebarThreadKey {
            switch sidebarTab {
            case .pinned, .active:
                .filteredThread(tab: sidebarTab, tabID: row.tabID)
            case .all, .overseers:
                .key(sessionID: row.sessionID, tabID: row.tabID)
            }
        }

        var parentIndexByIndex = [Int?](repeating: nil, count: rows.count)
        var stack: [Int] = []
        for index in rows.indices {
            while let candidateParentIndex = stack.last,
                  rows[candidateParentIndex].depth >= rows[index].depth
            {
                stack.removeLast()
            }
            parentIndexByIndex[index] = stack.last
            stack.append(index)
        }

        var subtreeSizes = Array(repeating: 1, count: rows.count)
        var subtreeActivityDates = rows.map { $0.lastUserMessageAt ?? $0.activityDate }
        var subtreeContainsActiveTab = rows.map { row in
            currentTabID.map { row.tabID == $0 } ?? false
        }
        var subtreeAttentionCounts = rows.map { row in
            attentionByTabID[row.tabID] != nil ? 1 : 0
        }
        for index in rows.indices.reversed() {
            guard let parentIndex = parentIndexByIndex[index] else { continue }
            subtreeSizes[parentIndex] += subtreeSizes[index]
            if subtreeActivityDates[index] > subtreeActivityDates[parentIndex] {
                subtreeActivityDates[parentIndex] = subtreeActivityDates[index]
            }
            subtreeContainsActiveTab[parentIndex] = subtreeContainsActiveTab[parentIndex] || subtreeContainsActiveTab[index]
            subtreeAttentionCounts[parentIndex] += subtreeAttentionCounts[index]
        }

        var hasChildren = Array(repeating: false, count: rows.count)
        for parentIndex in parentIndexByIndex.compactMap(\.self) {
            hasChildren[parentIndex] = true
        }

        var hiddenByCollapsedAncestor = Array(repeating: false, count: rows.count)
        var displayedRows: [AgentModeViewModel.SidebarSession] = []
        var hiddenDescendantTotal = 0
        var currentTabIDForcedOpenCollapsedBranch = false
        var collapsedHiddenTabIDs = Set<UUID>()
        displayedRows.reserveCapacity(rows.count)

        for index in rows.indices {
            guard !hiddenByCollapsedAncestor[index] else { continue }
            let key = threadKey(for: rows[index])
            let rowIsActive = currentTabID.map { rows[index].tabID == $0 } ?? false
            let descendantContainsActiveTab = subtreeContainsActiveTab[index] && !rowIsActive
            let wouldCollapse = hasChildren[index]
                && !isSearching
                && collapsedThreadKeys.contains(key)
            if wouldCollapse, descendantContainsActiveTab {
                currentTabIDForcedOpenCollapsedBranch = true
            }
            let shouldCollapse = wouldCollapse && !descendantContainsActiveTab
            let hiddenDescendantCount = shouldCollapse ? max(0, subtreeSizes[index] - 1) : 0
            hiddenDescendantTotal += hiddenDescendantCount
            let selfAttention = attentionByTabID[rows[index].tabID] != nil ? 1 : 0
            let hiddenAttentionCount = shouldCollapse
                ? max(0, subtreeAttentionCounts[index] - selfAttention)
                : 0

            displayedRows.append(rows[index].withThreadPresentation(
                depth: rows[index].depth,
                threadKey: key,
                hasThreadChildren: hasChildren[index],
                isThreadCollapsed: shouldCollapse,
                hiddenThreadDescendantCount: hiddenDescendantCount,
                hiddenThreadDescendantAttentionCount: hiddenAttentionCount,
                threadActivityDate: subtreeActivityDates[index]
            ))

            guard shouldCollapse, hiddenDescendantCount > 0 else { continue }
            let firstDescendantIndex = index + 1
            let endIndex = min(rows.count, firstDescendantIndex + hiddenDescendantCount)
            for descendantIndex in firstDescendantIndex ..< endIndex {
                hiddenByCollapsedAncestor[descendantIndex] = true
                collapsedHiddenTabIDs.insert(rows[descendantIndex].tabID)
            }
        }
        #if DEBUG
            perfRecorder.durationEvent(
                "sidebar.threadCollapse",
                startMS: startMS,
                fields: [
                    "collapsedThreadKeyCount": String(collapsedThreadKeys.count),
                    "displayedRowCount": String(displayedRows.count),
                    "hasCurrentTab": String(currentTabID != nil),
                    "hiddenDescendantTotal": String(hiddenDescendantTotal),
                    "inputRowCount": String(rows.count),
                    "searchActive": String(isSearching),
                    "source": source
                ]
            )
        #endif
        return ThreadCollapseResult(
            sessions: displayedRows,
            currentTabIDForcedOpenCollapsedBranch: currentTabIDForcedOpenCollapsedBranch,
            collapsedHiddenTabIDs: collapsedHiddenTabIDs
        )
    }

    static func applyThreadCollapse(
        _ rows: [AgentModeViewModel.SidebarSession],
        sidebarTab: AgentSidebarTab,
        collapsedThreadKeys: Set<AgentSidebarThreadKey>,
        attentionByTabID: [UUID: AgentSessionRunState],
        currentTabID: UUID?,
        searchText: String,
        diagnosticSource: String,
        perfRecorder: any AgentModePerfRecording
    ) -> [AgentModeViewModel.SidebarSession] {
        applyThreadCollapseWithMetadata(
            rows,
            sidebarTab: sidebarTab,
            collapsedThreadKeys: collapsedThreadKeys,
            attentionByTabID: attentionByTabID,
            currentTabID: currentTabID,
            searchText: searchText,
            diagnosticSource: diagnosticSource,
            perfRecorder: perfRecorder
        ).sessions
    }
}
