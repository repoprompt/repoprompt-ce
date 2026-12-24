import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import SwiftUI

// Custom groups sit between ungrouped pins and date sections. A grouped thread stays in its
// group even when pinned. Rows keep their own ids so grouping preserves row identity.
//
// SEARCH-HELPER: sidebar groups, group sections, collapsible group header.

extension AgentSidebarDateSectionBuilder {
    /// Rendered active rows with group sections. With no grouped rows this is exactly
    /// `renderedActiveRows(for: activeSections(for:))`, so ungrouped workspaces are unchanged.
    ///
    /// A collapsed group keeps only its first row as a carrier for the header (`hidesRow`).
    static func renderedActiveRowsWithGroups(
        for rows: [AgentModeViewModel.SidebarSession],
        collapsedGroups: Set<String>,
        searchText: String = "",
        now: Date = Date(),
        calendar: Calendar = .current,
        perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    ) -> [AgentSidebarRenderedActiveRow] {
        // Search temporarily expands groups without changing the user's saved collapse preference.
        // Rendering and selection/navigation all use this same effective set.
        let collapsedGroups = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? collapsedGroups : []
        guard rows.contains(where: { $0.depth == 0 && $0.searchFieldSource.sidebarGroup != nil }) else {
            return renderedActiveRows(for: activeSections(for: rows, now: now, calendar: calendar, perfRecorder: perfRecorder))
        }

        var rowsByGroup: [String: [AgentModeViewModel.SidebarSession]] = [:]
        var orderEntries: [(group: String, order: Int?)] = []
        var ungrouped: [AgentModeViewModel.SidebarSession] = []
        for thread in activeGroups(for: rows, now: now, calendar: calendar) {
            guard let name = thread.rows.first?.searchFieldSource.sidebarGroup else {
                ungrouped.append(contentsOf: thread.rows)
                continue
            }
            rowsByGroup[name, default: []].append(contentsOf: thread.rows)
            orderEntries.append((name, thread.rows.first?.searchFieldSource.sidebarGroupOrder))
        }

        var sections = activeSections(for: ungrouped, now: now, calendar: calendar, perfRecorder: perfRecorder)
        var rendered: [AgentSidebarRenderedActiveRow] = []
        if sections.first?.bucket == .pinned {
            appendActiveRows(for: [sections.removeFirst()], to: &rendered)
        }
        for name in DomainAgentSessionSidebarGroup.orderedGroups(orderEntries) {
            let groupRows = rowsByGroup[name] ?? []
            let collapsed = collapsedGroups.contains(name)
            for (rowIndex, session) in groupRows.enumerated() {
                if collapsed, rowIndex > 0 { break }
                rendered.append(AgentSidebarRenderedActiveRow(
                    session: session,
                    showsHeader: rowIndex == 0,
                    isFirstHeader: rendered.isEmpty,
                    headerTitle: name,
                    groupName: rowIndex == 0 ? name : nil,
                    isGroupCollapsed: collapsed,
                    groupRowCount: groupRows.count,
                    hidesRow: collapsed
                ))
            }
        }
        appendActiveRows(for: sections, to: &rendered)
        return rendered
    }
}

/// Header for one sidebar group: title, row count, and a collapse chevron.
struct AgentSidebarGroupSectionHeader: View {
    let title: String
    let rowCount: Int
    let isCollapsed: Bool
    var isFirst: Bool = false
    let onToggle: () -> Void

    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    private var metrics: AgentSidebarMetrics {
        AgentSidebarMetrics(preset: fontPreset)
    }

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 4) {
                HStack(spacing: metrics.rowSpacing) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: AgentSidebarMetrics.statusPlateSize)
                    Text(title)
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text("\(rowCount)")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .regular))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, metrics.rowHorizontalPadding)
        .padding(.top, isFirst ? metrics.firstSectionHeaderTopPadding : fontPreset.scaledClamped(14, max: 20))
        .padding(.bottom, fontPreset.scaledClamped(4, max: 6))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityAddTraits(.isHeader)
        .accessibilityLabel("\(title), \(rowCount) sessions, \(isCollapsed ? "collapsed" : "expanded")")
    }
}
