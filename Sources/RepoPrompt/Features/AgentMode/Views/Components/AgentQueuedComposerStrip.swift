import RepoPromptDesignSystem
import SwiftUI

struct AgentQueuedComposerStrip: View, Equatable {
    let items: [AgentQueuedComposerMessageProps]
    let onPromoteNow: (UUID) -> Void
    let onCancel: (UUID) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items
    }

    private var headerTitle: String {
        items.count > 1 ? "Queued · \(items.count)" : "Queued"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "text.badge.plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(headerTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.top, 5)

            ScrollView(.vertical, showsIndicators: items.count > 3) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(items) { item in
                        row(for: item)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 5)
            }
            .frame(height: min(112, CGFloat(items.count) * 26 + 5))
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
        )
    }

    private func row(for item: AgentQueuedComposerMessageProps) -> some View {
        HStack(spacing: 6) {
            if let workflowName = item.workflowName, !workflowName.isEmpty {
                Text(workflowName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
                    .lineLimit(1)
            }

            let fallback = item.attachmentCount > 0 ? "Queued attachments" : "Queued message"
            Text(item.displayText.isEmpty ? fallback : item.displayText)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if item.attachmentCount > 0 {
                Label("\(item.attachmentCount)", systemImage: "paperclip")
                    .font(.caption)
                    .accessibilityLabel("\(item.attachmentCount) attached files")
            }
            if item.taggedFileCount > 0 {
                Text("@\(item.taggedFileCount)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
            }

            Button {
                onPromoteNow(item.id)
            } label: {
                Image(systemName: "arrow.up.circle")
                    .font(.system(size: 13))
                    .foregroundStyle((!item.canPromoteNow || item.isReserved) ? Color.secondary.opacity(0.35) : Color.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!item.canPromoteNow || item.isReserved)
            .hoverTooltip("Send now")
            .accessibilityLabel("Send now")

            Button {
                onCancel(item.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(item.isReserved ? Color.secondary.opacity(0.35) : Color.secondary)
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .disabled(item.isReserved)
            .hoverTooltip("Cancel")
            .accessibilityLabel("Cancel")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
