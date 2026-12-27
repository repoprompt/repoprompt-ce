import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import SwiftUI

// Unified collapsible section headers and group-name sheet for the Agent Mode sidebar.
// Non-UI section sorting and partitioning live in `Models/AgentSidebarSectionProjection.swift`.
//
// SEARCH-HELPER: sidebar section header, collapsible section header, group name sheet.

/// Unified collapsible header for every sidebar section (Pinned, custom groups, Today/Yesterday/Previous,
/// Sessions, Overseers, and Archived). Shares the exact `AgentSidebarMetrics` grid so chevrons line up
/// with the search icon and row status plates, and titles line up with row titles.
struct AgentSidebarSectionHeader<TrailingContent: View>: View {
    let title: String
    let rowCount: Int
    let isCollapsed: Bool
    var isFirst: Bool = false
    var containsActive: Bool = false
    var attentionCount: Int = 0
    var subtitleBadge: String?
    var isDropTargeted: Bool = false
    var isToggleDisabled: Bool = false
    var contextMenuItems: (() -> [StableMenuItem])?
    let onToggle: () -> Void
    @ViewBuilder let trailingContent: () -> TrailingContent

    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    @State private var isHovered = false
    @StateObject private var contextMenuAnchor = StableMenuAnchor()

    private var metrics: AgentSidebarMetrics {
        AgentSidebarMetrics(preset: fontPreset)
    }

    init(
        title: String,
        rowCount: Int,
        isCollapsed: Bool,
        isFirst: Bool = false,
        containsActive: Bool = false,
        attentionCount: Int = 0,
        subtitleBadge: String? = nil,
        isDropTargeted: Bool = false,
        isToggleDisabled: Bool = false,
        contextMenuItems: (() -> [StableMenuItem])? = nil,
        onToggle: @escaping () -> Void,
        @ViewBuilder trailingContent: @escaping () -> TrailingContent = { EmptyView() }
    ) {
        self.title = title
        self.rowCount = rowCount
        self.isCollapsed = isCollapsed
        self.isFirst = isFirst
        self.containsActive = containsActive
        self.attentionCount = attentionCount
        self.subtitleBadge = subtitleBadge
        self.isDropTargeted = isDropTargeted
        self.isToggleDisabled = isToggleDisabled
        self.contextMenuItems = contextMenuItems
        self.onToggle = onToggle
        self.trailingContent = trailingContent
    }

    private var accessibilityText: String {
        var parts = ["\(title)", "\(rowCount) \(rowCount == 1 ? "session" : "sessions")", isCollapsed ? "collapsed" : "expanded"]
        if isCollapsed, attentionCount > 0 {
            parts.append("\(attentionCount) needing attention")
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onToggle) {
                headerLabel
            }
            .buttonStyle(.plain)
            .disabled(isToggleDisabled)

            trailingContent()
        }
        .padding(.horizontal, metrics.rowHorizontalPadding)
        .padding(.vertical, fontPreset.scaledClamped(3, max: 4))
        .background(headerBackground)
        .padding(.top, isFirst ? metrics.firstSectionHeaderTopPadding : fontPreset.scaledClamped(12, max: 18))
        .padding(.bottom, fontPreset.scaledClamped(2, max: 4))
        .frame(maxWidth: .infinity, alignment: .leading)
        .onHover { isHovered = $0 }
        .overlay(headerContextMenuOverlay)
        .accessibilityAddTraits(.isHeader)
        .accessibilityLabel(accessibilityText)
    }

    private var headerLabel: some View {
        let chevronColor: Color = isHovered && !isToggleDisabled ? .secondary : .secondary.opacity(0.6)
        let titleColor: Color = isHovered && !isToggleDisabled ? .primary : .secondary
        return HStack(spacing: 5) {
            HStack(spacing: metrics.rowSpacing) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .semibold))
                    .foregroundStyle(chevronColor)
                    .frame(width: AgentSidebarMetrics.statusPlateSize)
                Text(title)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .medium))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
            }
            Text("\(rowCount)")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .regular).monospacedDigit())
                .foregroundStyle(.tertiary)

            collapsedStatusDot
            subtitleBadgeView
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var collapsedStatusDot: some View {
        if isCollapsed, attentionCount > 0 {
            Circle()
                .fill(Color.orange)
                .frame(width: 6, height: 6)
                .hoverTooltip("\(attentionCount) \(attentionCount == 1 ? "session needs" : "sessions need") attention")
        } else if isCollapsed, containsActive {
            Circle()
                .fill(Color.accentColor.opacity(0.8))
                .frame(width: 5, height: 5)
                .hoverTooltip("Contains active session")
        }
    }

    @ViewBuilder
    private var subtitleBadgeView: some View {
        if let subtitleBadge {
            Text(subtitleBadge)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 9, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color(NSColor.labelColor).opacity(0.06))
                )
        }
    }

    private var headerBackground: some View {
        let radius = fontPreset.scaledClamped(8, max: 10)
        return RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(isDropTargeted ? Color.accentColor.opacity(0.14) : Color.clear)
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(isDropTargeted ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1)
            )
    }

    @ViewBuilder
    private var headerContextMenuOverlay: some View {
        if let contextMenuItems {
            StableMenuContextRegion(anchor: contextMenuAnchor, identifier: .init("AgentSidebar.SectionMenu"), items: contextMenuItems)
                .accessibilityHidden(true)
        }
    }
}

/// Backwards-compatible convenience alias for custom group headers.
struct AgentSidebarGroupSectionHeader: View {
    let title: String
    let rowCount: Int
    let isCollapsed: Bool
    var isFirst: Bool = false
    let onToggle: () -> Void

    var body: some View {
        AgentSidebarSectionHeader(
            title: title,
            rowCount: rowCount,
            isCollapsed: isCollapsed,
            isFirst: isFirst,
            onToggle: onToggle
        )
    }
}

/// Compact sheet for creating or renaming a custom sidebar group.
struct AgentSidebarGroupNameSheet: View {
    let title: String
    let confirmLabel: String
    @Binding var groupNameText: String
    let onConfirm: (String) -> Void
    let onCancel: () -> Void

    @FocusState private var isFocused: Bool

    private var normalizedName: String? {
        DomainAgentSessionSidebarGroup.normalizedName(groupNameText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)

            TextField("Group name", text: $groupNameText)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit(submitIfValid)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(confirmLabel, action: submitIfValid)
                    .keyboardShortcut(.defaultAction)
                    .disabled(normalizedName == nil)
            }
        }
        .padding(18)
        .frame(width: 300)
        .onAppear { isFocused = true }
    }

    private func submitIfValid() {
        guard let name = normalizedName else { return }
        onConfirm(name)
    }
}
