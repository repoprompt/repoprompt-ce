import RepoPromptDesignSystem
import SwiftUI

/// An admitted send is immediately visible as an optimistic user bubble while routing,
/// workspace creation, or worktree preparation runs. Deliberately does not claim the
/// global Escape shortcut so dismissing menus or popovers never cancels a send.
struct AgentPendingComposerSubmissionView: View {
    let composerUI: AgentComposerUIStore
    let tabID: UUID?
    let onCancel: (UUID) -> Void

    @Environment(\.repoPromptFontScalePreset) private var fontPreset

    private var pending: AgentComposerPendingSubmission? {
        composerUI.pendingSubmissions.values.first { $0.destinationTabID == tabID }
    }

    private var statusText: String {
        guard let pending else { return "" }
        if pending.isChoosingWorkflow {
            return "Choosing workflow…"
        }
        if composerUI.props.isRoutingFreshTask {
            return "Choosing model and effort…"
        }
        return "Sending…"
    }

    var body: some View {
        if let pending {
            HStack {
                Spacer(minLength: 60)

                VStack(alignment: .trailing, spacing: 6) {
                    if !pending.text.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(pending.text)
                                .font(fontPreset.standardFont)
                                .textSelection(.enabled)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(12)
                        .background(BubbleColors.lightBlue.opacity(0.85))
                        .cornerRadius(20)
                    }

                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(statusText)
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10.5))
                            .foregroundStyle(.secondary)
                        Button("Cancel") { onCancel(pending.id) }
                            .font(fontPreset.swiftUIFont(sizeAtNormal: 10.5, weight: .medium))
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 4)
                }
            }
            .accessibilityIdentifier("agentComposer.pendingSend")
        }
    }
}
