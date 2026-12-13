import AppKit
import RepoPromptWorkspaceCore
import SwiftUI

/// The 8 pt workspace-colour dot shown before a workspace name (workspace picker rows, Manage
/// Workspaces recovery-copy rows). The hairline keeps pale colours legible on light backgrounds.
struct WorkspaceColorDot: View {
    let color: WorkspaceColor

    var body: some View {
        Circle()
            .fill(color.color)
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
            .frame(width: 8, height: 8)
            .accessibilityElement()
            .accessibilityLabel(color.accessibilityLabel)
    }
}

/// The `Workspace Color` context-menu section on workspace rows and the window title: None plus the fixed
/// palette, with a native checkmark on the current choice.
struct WorkspaceColorMenuSection: View {
    let selection: WorkspaceColor?
    let onSelect: (WorkspaceColor?) -> Void

    var body: some View {
        Section("Workspace Color") {
            Picker(
                "Workspace Color",
                selection: Binding(get: { selection }, set: { onSelect($0) })
            ) {
                Text("None").tag(WorkspaceColor?.none)
                ForEach(WorkspaceColor.allCases) { color in
                    Label {
                        Text(color.displayName)
                    } icon: {
                        Image(nsImage: color.menuSwatchImage)
                    }
                    .labelStyle(.titleAndIcon)
                    .tag(WorkspaceColor?.some(color))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }
}

extension View {
    /// Attaches the `Workspace Color` context menu only when `onSelect` is provided, so surfaces
    /// that cannot be coloured (System, recovery copies) keep their default right-click.
    @ViewBuilder
    func workspaceColorContextMenu(
        selection: WorkspaceColor?,
        onSelect: ((WorkspaceColor?) -> Void)?
    ) -> some View {
        if let onSelect {
            contextMenu {
                WorkspaceColorMenuSection(selection: selection, onSelect: onSelect)
            }
        } else {
            self
        }
    }
}

/// Observed by the line and title menu only. A colour change need not redraw the session list.
@MainActor
final class WorkspaceAccentModel: ObservableObject {
    struct State: Equatable {
        var workspaceID: UUID?
        var color: WorkspaceColor?
    }

    @Published private(set) var state = State()
    private var workspaceGeneration = UUID()
    var onSelectColor: (UUID, WorkspaceColor?) -> Void = { _, _ in }

    func update(workspaceID: UUID?, color: WorkspaceColor?) {
        let next = State(workspaceID: workspaceID, color: workspaceID == nil ? nil : color)
        if state.workspaceID != workspaceID { workspaceGeneration = UUID() }
        if next != state {
            state = next
        }
    }

    /// Capture the title's identity when the menu is built. WindowState rechecks it at dispatch.
    var menuAction: ((WorkspaceColor?) -> Void)? {
        guard let id = state.workspaceID else { return nil }
        return { [weak self, workspaceGeneration] color in
            guard let self, self.workspaceGeneration == workspaceGeneration else { return }
            onSelectColor(id, color)
        }
    }
}

struct WorkspaceAccentLine: View {
    @ObservedObject var model: WorkspaceAccentModel

    var body: some View {
        if let color = model.state.color {
            Rectangle()
                .fill(color.color.opacity(0.85))
                .frame(height: 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct WorkspaceTitleColorMenu: ViewModifier {
    @ObservedObject var model: WorkspaceAccentModel

    func body(content: Content) -> some View {
        content.workspaceColorContextMenu(selection: model.state.color, onSelect: model.menuAction)
    }
}
