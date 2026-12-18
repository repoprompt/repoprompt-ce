import AppKit
import RepoPromptDesignSystem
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
                ForEach(WorkspaceColor.pickerColors(including: selection)) { color in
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

/// Observed by the title dot and title menu only. A colour change need not redraw the session list.
@MainActor
final class WorkspaceAccentModel: ObservableObject {
    struct State: Equatable {
        var workspaceID: UUID?
        var color: WorkspaceColor?
    }

    @Published private(set) var state = State()
    private var activation: UInt64?
    private(set) var menuAction: ((WorkspaceColor?) -> Void)?

    func update(
        workspaceID: UUID?,
        color: WorkspaceColor?,
        activation: UInt64,
        menuAction: ((WorkspaceColor?) -> Void)?
    ) {
        let next = State(workspaceID: workspaceID, color: workspaceID == nil ? nil : color)
        // A rapid switch away and back can leave the title unchanged. Refresh the
        // captured menu even then, without invalidating the rest of the window.
        guard next != state || self.activation != activation || (self.menuAction == nil) != (menuAction == nil) else { return }
        self.activation = activation
        self.menuAction = menuAction
        state = next
    }
}

/// The window (workspace) colour: a dot before the title, shown only when a colour is set. Clicking
/// it opens the Window Color menu (also under the title's `…` menu).
struct WorkspaceTitleColorDot: View {
    @ObservedObject var model: WorkspaceAccentModel

    var body: some View {
        if let color = model.state.color {
            if let select = model.menuAction {
                StableMenuButton(items: { Self.menuItems(current: color, select: select) }, triggerStyle: .plain) {
                    WorkspaceColorDot(color: color)
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .hoverTooltip("Window color: \(color.displayName)")
            } else {
                WorkspaceColorDot(color: color)
                    .padding(.trailing, 2)
                    .allowsHitTesting(false)
            }
        }
    }

    static func menuItems(current: WorkspaceColor?, select: @escaping (WorkspaceColor?) -> Void) -> [StableMenuItem] {
        var items: [StableMenuItem] = [
            .header("Window Color"),
            .action("None", isSelected: current == nil, imageSystemName: "circle") { select(nil) },
            .separator
        ]
        items += WorkspaceColor.pickerColors(including: current).map { color -> StableMenuItem in
            .action(color.displayName, isSelected: color == current, imageSystemName: "circle.fill", imageColor: color.nsColor) {
                select(color)
            }
        }
        return items
    }
}

/// Right-click on the window title opens the Window Color menu. Uses the AppKit-backed context
/// region (as sidebar rows do): a SwiftUI `.contextMenu` never receives right-clicks in the titlebar.
struct WorkspaceTitleColorMenu: ViewModifier {
    @ObservedObject var model: WorkspaceAccentModel
    @StateObject private var anchor = StableMenuAnchor()

    func body(content: Content) -> some View {
        content.overlay {
            if model.menuAction != nil {
                StableMenuContextRegion(anchor: anchor) {
                    guard let select = model.menuAction else { return [] }
                    return WorkspaceTitleColorDot.menuItems(current: model.state.color, select: select)
                }
                .accessibilityHidden(true)
            }
        }
    }
}
