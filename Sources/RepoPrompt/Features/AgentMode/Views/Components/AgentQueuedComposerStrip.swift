import RepoPromptDesignSystem
import SwiftUI

struct AgentQueuedComposerStrip: View, Equatable {
    let items: [AgentQueuedComposerMessageProps]
    let onPromoteNow: (UUID) -> Void
    let onCancel: (UUID) -> Void

    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items
    }

    private var headerTitle: String {
        items.count > 1 ? "Queued · \(items.count)" : "Queued"
    }

    private var rowHeight: CGFloat {
        fontPreset.scaledClamped(30, min: 28, max: 38)
    }

    private var maxVisibleRowsHeight: CGFloat {
        rowHeight * 3.5
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "text.line.last.and.arrowtriangle.forward")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(headerTitle)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)

            Divider()
                .opacity(0.4)

            ScrollView(.vertical, showsIndicators: items.count > 3) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Divider()
                                .opacity(0.35)
                                .padding(.leading, 26)
                        }
                        AgentQueuedComposerRow(
                            item: item,
                            fontPreset: fontPreset,
                            onPromoteNow: { onPromoteNow(item.id) },
                            onCancel: { onCancel(item.id) }
                        )
                    }
                }
            }
            .frame(height: min(maxVisibleRowsHeight, CGFloat(items.count) * rowHeight))
        }
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }
}

private struct AgentQueuedComposerRow: View {
    let item: AgentQueuedComposerMessageProps
    let fontPreset: FontScalePreset
    let onPromoteNow: () -> Void
    let onCancel: () -> Void

    @State private var isRowHovered = false
    @State private var isSendHovered = false
    @State private var isCancelHovered = false

    private var canPromote: Bool {
        item.canPromoteNow && !item.isReserved
    }

    private var previewText: String {
        if !item.displayText.isEmpty { return item.displayText }
        return item.attachmentCount > 0 ? "Queued attachments" : "Queued message"
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "arrow.turn.down.right")
                .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
                .foregroundStyle(.tertiary)
                .frame(width: 12)

            if let workflowName = item.workflowName, !workflowName.isEmpty {
                Text(workflowName)
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                    .lineLimit(1)
            }

            Text(previewText)
                .font(fontPreset.swiftUIFont(sizeAtNormal: 12))
                .foregroundStyle(item.isReserved ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hoverTooltip(previewText)

            if item.attachmentCount > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "paperclip")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 9.5, weight: .medium))
                    Text("\(item.attachmentCount)")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium, design: .monospaced))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color.secondary.opacity(0.1), in: Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(item.attachmentCount) attached files")
            }

            if item.taggedFileCount > 0 {
                Text("@\(item.taggedFileCount)")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.secondary.opacity(0.1), in: Capsule())
            }

            Button(action: onPromoteNow) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 9.5, weight: .semibold))
                    Text("Send now")
                        .font(fontPreset.swiftUIFont(sizeAtNormal: 10.5, weight: .medium))
                }
                .foregroundStyle(
                    !canPromote
                        ? Color.secondary.opacity(0.4)
                        : (isSendHovered ? Color.accentColor : Color.primary.opacity(0.78))
                )
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    !canPromote
                        ? Color.secondary.opacity(0.05)
                        : (isSendHovered ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.055)),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(!canPromote)
            .onHover { isSendHovered = $0 }
            .hoverTooltip(
                item.isReserved
                    ? "Sending next…"
                    : (canPromote ? "Send immediately to steer the active run" : "Send now unavailable right now")
            )
            .accessibilityLabel("Send now")

            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(fontPreset.swiftUIFont(sizeAtNormal: 9.5, weight: .semibold))
                    .foregroundStyle(
                        item.isReserved
                            ? Color.secondary.opacity(0.35)
                            : (isCancelHovered ? Color.primary : Color.secondary)
                    )
                    .frame(width: 20, height: 20)
                    .background(
                        isCancelHovered && !item.isReserved ? Color.primary.opacity(0.09) : Color.clear,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .disabled(item.isReserved)
            .onHover { isCancelHovered = $0 }
            .hoverTooltip(item.isReserved ? "Already being sent" : "Cancel and return to composer")
            .accessibilityLabel("Cancel queued message")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(isRowHovered ? Color.primary.opacity(0.025) : Color.clear)
        .onHover { isRowHovered = $0 }
    }
}
