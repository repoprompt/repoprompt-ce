import RepoPromptDesignSystem
import RepoPromptWorkspaceCore
import SwiftUI

/// The workspace sticker's face: a rounded square filled with the workspace colour, or a dashed
/// placeholder for None. Decorative; the enclosing button carries the label.
struct WorkspaceSticker: View {
    let color: WorkspaceColor?
    var size: CGFloat = 20

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size / 4, style: .continuous)
        Group {
            if let color {
                shape
                    .fill(color.color)
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
            } else {
                shape.strokeBorder(
                    Color.secondary.opacity(0.35),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 2])
                )
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// One row of swatches: None, then the palette. A click applies at once and leaves the picker open;
/// the ring follows `selection` when the caller re-renders with the stored colour.
struct WorkspaceColorSwatchPicker: View {
    let selection: WorkspaceColor?
    let onSelect: (WorkspaceColor?) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(WorkspaceColorPickerOption.options(selection: selection)) { option in
                Button {
                    onSelect(option.color)
                } label: {
                    WorkspaceSticker(color: option.color, size: 16)
                        .frame(width: 22, height: 22)
                        .overlay {
                            if option.isSelected {
                                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                    .strokeBorder(Color.accentColor, lineWidth: 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverTooltip(option.label)
                .accessibilityLabel(option.label)
                .accessibilityAddTraits(option.isSelected ? .isSelected : [])
            }
        }
        .padding(10)
    }
}
