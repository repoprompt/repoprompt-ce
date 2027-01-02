import RepoPromptDesignSystem
import RepoPromptFileSystem
import RepoPromptWorkspaceContext
import SwiftUI

/// Inline workspace browser for the Context Composer Selections tab.
/// Renders the browse-mode metarow, search field, scope chips, and tree/search rows
/// over `AgentContextFileBrowseModel`; enabled checkboxes mutate the captured chat
/// selection immediately through the model.
struct AgentContextFileBrowseView: View {
    let model: AgentContextFileBrowseModel

    @Environment(\.repoPromptFontScalePreset) private var fontPreset
    @FocusState private var focus: AgentContextFileBrowseFocusTarget?

    private var isSearchMode: Bool {
        !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var queryBinding: Binding<String> {
        Binding(
            get: { model.query },
            set: { model.setQuery($0) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            metarow
            searchRow
            scopeRow
            browseRegion
        }
        .onAppear {
            focus = model.focusTarget
        }
        .onChange(of: model.focusTarget) { _, target in
            guard focus != target else { return }
            focus = target
        }
        .onChange(of: focus) { _, newValue in
            guard let newValue, newValue != model.focusTarget else { return }
            model.setFocusTarget(newValue)
        }
        .onChange(of: model.accessibilityAnnouncement) { _, announcement in
            guard let announcement else { return }
            AccessibilityNotification.Announcement(announcement.message).post()
        }
    }

    // MARK: - Metarow

    private var metarow: some View {
        HStack(spacing: 10) {
            Text("Add files")
                .font(fontPreset.standardFont.weight(.semibold))
            if let notice = model.notice {
                Text(notice.message)
                    .font(fontPreset.captionFont)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
            Button {
                model.end()
            } label: {
                Text("Done")
                    .font(fontPreset.captionFont)
            }
            .buttonStyle(CustomButtonStyle(verticalPadding: 4, horizontalPadding: 9))
            .hoverTooltip("Return to selection review")
        }
    }

    // MARK: - Search row

    private var searchRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search files", text: queryBinding)
                .textFieldStyle(.plain)
                .focused($focus, equals: .search)
                .onKeyPress(.downArrow) {
                    model.focusNextRow()
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    model.focusPreviousRow()
                    return .handled
                }
                .onExitCommand {
                    model.clearQueryOrEnd()
                }
            if !model.query.isEmpty {
                Button {
                    model.setQuery("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .hoverTooltip("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .agentContextDrawerTextInputSurface()
    }

    // MARK: - Scope row

    private var scopeRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                scopeChip(
                    title: "All roots",
                    isActive: model.rootScope == .allRoots,
                    tooltip: "Browse every workspace root"
                ) {
                    model.setRootScope(.allRoots)
                }
                ForEach(model.roots, id: \.id) { root in
                    scopeChip(
                        title: root.scopeLabel,
                        isActive: model.rootScope == .root(root.id),
                        tooltip: root.physicalPath
                    ) {
                        model.setRootScope(.root(root.id))
                    }
                }
                Divider()
                    .frame(height: fontPreset.scaledMetric(14))
                codemapChip
            }
        }
    }

    private func scopeChip(
        title: String,
        isActive: Bool,
        tooltip: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 160)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    isActive ? Color.accentColor.opacity(0.16) : Color.clear,
                    in: Capsule()
                )
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .hoverTooltip(tooltip)
        .accessibilityLabel(title)
        .accessibilityValue(isActive ? "Active scope" : "Inactive scope")
    }

    private var codemapChip: some View {
        let isActive = model.addMode == .codemapOnly
        let isDisabled = model.codeMapsGloballyDisabled
        return Button {
            model.setAddMode(isActive ? .full : .codemapOnly)
        } label: {
            Text("Codemap")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 11, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    isActive ? Color.purple.opacity(0.16) : Color.clear,
                    in: Capsule()
                )
                .foregroundStyle(isDisabled ? Color.secondary.opacity(0.5) : (isActive ? Color.purple : Color.secondary))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .hoverTooltip(
            isDisabled
                ? "Codemaps are globally disabled in Settings"
                : "Add newly checked files as codemap-only entries"
        )
        .accessibilityLabel("Codemap add mode")
        .accessibilityValue(isDisabled ? "Unavailable, codemaps are globally disabled" : (isActive ? "On" : "Off"))
    }

    // MARK: - Browse region

    private var browseRegion: some View {
        Group {
            switch model.phase {
            case .inactive, .loadingRoots:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .unavailable(reason):
                unavailableState(reason)
            case .ready:
                if isSearchMode, model.rows.isEmpty {
                    agentContextDrawerEmptyState(
                        fontPreset: fontPreset,
                        icon: "magnifyingglass",
                        title: "No matches",
                        subtitle: "No files match this search."
                    )
                } else {
                    rowsScrollView
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.16))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.16), lineWidth: 0.5)
        )
    }

    private var rowsScrollView: some View {
        let revisions = model.displayRevision
        return AppKitContextFileBrowseListView(
            model: model,
            rows: model.rows,
            isSearchMode: isSearchMode,
            focusTarget: model.focusTarget,
            expandedNodeIDs: model.expandedNodeIDs,
            addMode: model.addMode,
            codeMapsGloballyDisabled: model.codeMapsGloballyDisabled,
            tokenRevision: revisions.token,
            statusRevision: revisions.status,
            fontPreset: fontPreset
        )
    }

    static func tokenText(for estimate: AgentContextFileBrowseTokenEstimate) -> String {
        switch estimate {
        case .notRequested, .loading, .unavailable:
            return "—"
        case let .known(tokens):
            if tokens < 1000 { return "~\(tokens)" }
            if tokens < 1_000_000 { return "~" + String(format: "%.1fk", Double(tokens) / 1000) }
            return "~" + String(format: "%.1fM", Double(tokens) / 1_000_000)
        }
    }

    // MARK: - Empty states

    @ViewBuilder
    private func unavailableState(_ reason: AgentContextFileBrowseUnavailableReason) -> some View {
        switch reason {
        case .noRoots:
            agentContextDrawerEmptyState(
                fontPreset: fontPreset,
                icon: "folder.badge.questionmark",
                title: "No workspace roots",
                subtitle: "Add a folder to the workspace to browse files."
            )
        case .sessionRootsUnavailable:
            agentContextDrawerEmptyState(
                fontPreset: fontPreset,
                icon: "externaldrive.badge.questionmark",
                title: "Workspace unavailable",
                subtitle: "The Agent worktree roots for this chat are no longer available."
            )
        case .catalogChanged:
            agentContextDrawerEmptyState(
                fontPreset: fontPreset,
                icon: "arrow.clockwise",
                title: "Workspace changed",
                subtitle: "Select Done, then browse again to refresh files."
            )
        case .selectionTargetUnavailable:
            agentContextDrawerEmptyState(
                fontPreset: fontPreset,
                icon: "doc.text.magnifyingglass",
                title: "Selection unavailable",
                subtitle: "Selection is no longer available."
            )
        }
    }
}
